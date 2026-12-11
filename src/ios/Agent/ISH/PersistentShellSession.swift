import Foundation

private let logger = AppLogger(category: "PersistentShell")

// [feat-opencode-import] Persistent shell session ("persistent PTY", modeled
// on opencode's packages/core/src/persistent-pty).
//
// WHY THIS SHAPE
// --------------
// OpenMinis runs every shell_execute as a fresh `/bin/sh -c` (through
// ISHExecutionCoordinator.execute), so nothing survives between calls: no
// cwd, no exported environment, no background jobs, no way to observe a
// long-running service incrementally or stop it. This manager keeps ONE
// long-lived `sh` process — the "broker" — alive per chat session and drives
// it with small, short-lived execute() calls:
//
//   * input  — the host enqueues a command as a file (`in/<seq>`) the broker
//              polls every 100ms. The iSH guest kernel does not implement
//              FIFOs (deps/ish/kernel/fs.c has no fifo support), so a plain
//              command queue on the guest filesystem is the only reliable
//              in-guest channel.
//   * output — the broker's stdout pipes back in real time through the
//              long-running execute() call's lineCallback (delivered on the
//              main queue, the same guarantee +ISHCommand.swift relies on).
//   * stop   — the host writes a `kill` marker file; the broker sends SIGINT
//              to its most recent background job.
//
// COMMAND-COMPLETION DETECTION (the hard part, with its documented limits)
// -----------------------------------------------------------------------
// An interactive shell has no native "this command finished" signal. The
// broker therefore emits a sentinel around every command:
//
//     @@MINIS-SH-SESSION@@ READY
//     @@MINIS-SH-SESSION@@ <seq> START
//     <command output>
//     @@MINIS-SH-SESSION@@ <seq> DONE <exit-code>
//     @@MINIS-SH-SESSION@@ HEARTBEAT <pid>      (while a background job lives)
//
// The DONE line is authoritative for foreground commands: it fires exactly
// when the foreground command exits, with its exit code. Deliberate limits:
//
//   1. No real TTY. The executor gives the broker pipes, not a pty, and the
//      kernel's single global pty is owned by the in-app Terminal UI
//      (ISHKernel.executeCommand/sendInput) — a second consumer would
//      corrupt that UI. Consequences: full-screen programs (vim, top, ssh)
//      are out of scope; a foreground child gets stdin=/dev/null just like
//      shell_execute does today, so a bare `python3` REPL exits immediately
//      (use `python3 script.py` / `python3 -c` instead); and a foreground
//      command BLOCKS the broker until it exits — run long tasks in the
//      background (`cmd &`) and drive them with HEARTBEAT/interrupt/close.
//      A future follow-up that adds a pty allocation to ISHShellExecutor
//      (new ObjC API — out of scope for a new-files-only change) would
//      unlock raw interactive programs.
//   2. A silent foreground command that outruns the idle reaper with no
//      pending waiter is reaped together with its broker. `send(waitSeconds:)`
//      / `waitForCompletion` parks a waiter, which pins the session.
//   3. The executor accumulates the FULL session transcript in memory and
//      hands it back on exit, so sessions are hard-capped (maxLifetime) and
//      reaped on idle; the host side keeps only a bounded tail (ring buffer).
//
// RESOURCE SAFETY: per-chat session, a global cap with LRU eviction, a
// 64KB tail ring buffer, a 10-minute idle reaper, and a 30-minute hard
// lifetime enforced by the coordinator's own execute() timeout machinery.

// MARK: - Manager

/// [feat-opencode-import] Process-wide registry of persistent shell
/// sessions. All state is touched on the main actor only: executor line
/// callbacks arrive on the main queue (ISHShellExecutor.m dispatches them
/// there) and pid callbacks hop in explicitly, mirroring
/// AIChatViewModel+ISHCommand.
@MainActor
final class PersistentShellSession {

    static let shared = PersistentShellSession()

    // MARK: Tunables (documented; not user-facing)

    /// Max concurrent broker processes. iSH forks are cheap, but the
    /// executor keeps a reader thread per live execution, so keep this low.
    static let maxSessions = 8

    /// Auto-close a session that produced no output, received no input, and
    /// has no pending waiter for this long. Keeps zombie brokers from
    /// pinning executor reader threads and keeping the kernel warm.
    static let idleTimeout: TimeInterval = 600 // 10 minutes

    /// Hard lifetime of one broker. Passed to the coordinator as the
    /// execute() timeout: when it fires, the coordinator kills the process
    /// group and resumes us with a non-zero exit, which we translate to
    /// .dead so the agent can restart.
    static let maxLifetime: TimeInterval = 1800 // 30 minutes

    /// Per-session output ring buffer cap on the host side.
    static let ringBufferChars = 64_000

    /// Timeout for the short "input write" execute() calls.
    static let inputWriteTimeout: TimeInterval = 10

    /// Default wait budget, and a ceiling, so no wait can hang the agent's
    /// turn indefinitely.
    static let defaultWaitTimeout: TimeInterval = 30
    static let maxWaitTimeout: TimeInterval = 300

    /// Broker polling interval (in the broker script) in tenths of a second.
    static let brokerSleepTenths = 1

    // MARK: Nested types

    /// Sentinel prefix shared with the broker script. Distinctive enough
    /// that a user command echoing it back is the only false-positive path.
    static let sentinel = "@@MINIS-SH-SESSION@@"

    enum Status: Equatable, Sendable {
        case notStarted
        case starting
        case running // broker alive, no foreground command pending
        case busy    // broker alive, a foreground command is running
        case dead(String)
    }

    /// Outcome of a completion wait / send-with-wait.
    struct Poll: Sendable {
        let sequence: Int
        /// True when the DONE sentinel for `sequence` was observed.
        let completed: Bool
        let exitCode: Int?
        /// Tail of the session output observed around the wait.
        let newOutput: String
        /// Human/model-facing note when `completed` is false or the session
        /// died. Empty on clean completion.
        let note: String
    }

    struct Errors: Error {
        struct SendFailed: Error { let detail: String }
        struct SessionUnavailable: Error { let reason: String }
    }

    private struct Session {
        /// Guest-safe key used in the broker's dir name.
        let key: String
        /// Guest command-queue dir. Computed (not stored) so the memberwise
        /// init stays `Session(key:)`.
        var dir: String { "/tmp/minis-ps/" + key }
        var status: Status = .notStarted
        var brokerTask: Task<Void, Never>?
        var brokerPid: Int32 = 0
        /// Next command-file number the host will write. Lockstep with the
        /// broker's own counter, which only advances after consuming a file.
        var nextSeq = 0
        /// Highest sequence number whose DONE sentinel we observed.
        var doneSeq = -1
        var lastExitCode: Int?
        /// Most recent background-job pid the broker reported via heartbeat.
        var lastBackgroundPid: Int32 = 0
        // Output retention: only the bounded tail is kept on the host.
        var tail: String = ""
        var totalEmitted = 0 // monotonic char count; never decremented
        var tailEvicted = false
        var lastActivity = Date()
        var startedAt: Date?
        /// Waiters parked on a DONE sentinel, keyed by sequence.
        var waiters: [Int: [CheckedContinuation<Poll, Never>]] = [:]
        /// True while a waitForCompletion is parked — pins the session
        /// from the idle reaper.
        var hasWaiter = false
    }

    /// Sessions keyed by the caller-supplied chat session id (fsSessionId).
    private var sessions: [String: Session] = [:]

    private let reaperTask: Task<Void, Never>

    /// [T-ish-killpg-main-thread-watchdog] killProcessGroup takes iSH's
    /// kernel-wide pids_lock and can block for seconds; NEVER call it on the
    /// main thread. The coordinator runs its kills on its own killQueue; we
    /// use an equivalent private one.
    private static let killQueue = DispatchQueue(label: "com.openminis.persistent-shell.kill", qos: .userInitiated)

    private init() {
        // Periodic sweep of idle sessions. Plain main-actor Task + sleep
        // loop: no timers, no Combine, O(#sessions) every 30s.
        reaperTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000) // 30s
                guard let self else { return }
                self.sweepIdleSessions()
            }
        }
    }

    // MARK: - Public API

    /// Idempotent bring-up of the session's broker. Safe to call before
    /// every other use. Returns true when the broker is (or became) ready.
    @discardableResult
    func ensureStarted(sessionId: String) async -> Bool {
        guard ISHKernel.shared.isBooted else {
            upsertStatus(sessionId, .dead("iSH kernel not booted"))
            return false
        }
        guard var s = sessions[sessionId] else {
            // First use: create the slot, enforce the global cap, launch.
            if sessions.count >= Self.maxSessions,
               let victim = lruIdleSession(excluding: sessionId) {
                close(sessionId: victim, reason: "session limit reached (LRU eviction)")
            }
            sessions[sessionId] = Session(key: Self.key(for: sessionId))
            return await startBroker(sessionId: sessionId)
        }
        switch s.status {
        case .notStarted, .starting:
            return await awaitBrokerReady(sessionId: sessionId)
        case .running, .busy:
            return true
        case .dead:
            // Dead sessions are one-shot: the input queue's sequence number
            // is no longer trustworthy, so restart cleans the guest dir and
            // relaunches the broker with seq 0.
            return await restart(sessionId: sessionId, &s)
        }
    }

    /// Enqueue one command line into the session's persistent shell. The
    /// line runs in the broker's own shell: cwd, exported env, functions
    /// and background jobs from earlier sends all still apply.
    ///
    /// Returns the sequence number. With `waitSeconds > 0`, also blocks (up
    /// to that many, capped at `maxWaitTimeout`) for the command's DONE
    /// sentinel. When the wait times out the command keeps running: poll
    /// again with `waitForCompletion` / `output`.
    ///
    /// Throws when the session cannot accept input; the session is then
    /// marked `.dead` (the input queue may be out of sync — restart via
    /// `ensureStarted`).
    @discardableResult
    func send(sessionId: String, line: String, waitSeconds: Int = 0) async throws -> Int {
        guard await ensureStarted(sessionId: sessionId) else {
            let reason = sessions[sessionId]?.status.description ?? "not started"
            throw Errors.SessionUnavailable(reason: reason)
        }
        let seq = nextSeq(of: sessionId)
        do {
            try await queueInput(sessionId: sessionId, seq: seq, line: line)
        } catch {
            // The input file may or may not have landed in the guest; the
            // host/guest lockstep is now uncertain, so the session must be
            // restarted before its next send.
            upsertStatus(sessionId, .dead("input write failed: \(error)"))
            throw Errors.SendFailed(detail: "\(error)")
        }
        if waitSeconds > 0 {
            _ = await waitForCompletion(sessionId: sessionId, sequence: seq,
                                        timeout: TimeInterval(waitSeconds))
        }
        return seq
    }

    /// Block until the DONE sentinel for `sequence` arrives, or `timeout`
    /// elapses, or the session dies. Never unbounded: a timeout always
    /// resolves with `completed == false`.
    func waitForCompletion(sessionId: String, sequence: Int,
                           timeout: TimeInterval = PersistentShellSession.defaultWaitTimeout) async -> Poll {
        let cap = min(max(timeout, 0.5), Self.maxWaitTimeout)
        guard let s0 = sessions[sessionId] else {
            return Poll(sequence: sequence, completed: false, exitCode: nil,
                        newOutput: "", note: "no such session")
        }
        // Fast paths: sentinel already in, or session already dead.
        if s0.doneSeq >= sequence {
            return Poll(sequence: sequence, completed: true, exitCode: s0.lastExitCode,
                        newOutput: String(s0.tail.suffix(4000)),
                        note: s0.doneSeq > sequence ? "(stale: a later command finished last)" : "")
        }
        if s0.status.isDead {
            return Poll(sequence: sequence, completed: false, exitCode: nil,
                        newOutput: "", note: "session dead: \(s0.status.reasonDescription())")
        }

        // Park. Registration and the timeout scheduler both happen inside
        // withCheckedContinuation's synchronous (main-actor) closure, so no
        // sentinel can land between them. The `waiters` table is the single
        // authority: a continuation removed from it can never be resumed
        // twice (same claim-once discipline as the coordinator's
        // [T-ish-continuation-double-resume], confined to MainActor so a
        // plain table test suffices — no lock needed).
        var s = s0
        s.hasWaiter = true
        sessions[sessionId] = s

        return await withCheckedContinuation { continuation in
            // Synchronous on the main actor: swap in the real continuation.
            guard var s2 = sessions[sessionId] else {
                continuation.resume(returning: Poll(sequence: sequence, completed: false,
                                                    exitCode: nil, newOutput: "",
                                                    note: "session gone"))
                return
            }
            if s2.status.isDead {
                s2.hasWaiter = s2.waiters.isEmpty
                sessions[sessionId] = s2
                continuation.resume(returning: Poll(sequence: sequence, completed: false,
                                                    exitCode: nil, newOutput: "",
                                                    note: "session dead: \(s2.status.reasonDescription())"))
                return
            }
            s2.waiters[sequence, default: []].append(continuation)
            s2.hasWaiter = true
            sessions[sessionId] = s2
            // Timeout scheduler. If a DONE sentinel wins first, the
            // continuation is already out of the table and claimWaiter
            // below is a no-op; the sleeping task then just ends.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(cap * 1_000_000_000))
                self?.claimWaiter(sessionId: sessionId, sequence: sequence,
                                  timeoutSeconds: cap, continuation: continuation)
            }
        }
    }

    /// Output observed since `totalChars` (the `totalChars` returned by the
    /// previous call; pass 0 for the whole retained tail). When the
    /// bounded tail had to evict older lines, `olderOutputEvicted` is true
    /// and the slice starts from the beginning of what is retained.
    func output(sessionId: String, since totalChars: Int) -> (newOutput: String, totalChars: Int, olderOutputEvicted: Bool) {
        guard let s = sessions[sessionId] else { return ("", 0, false) }
        let emitted = s.totalEmitted
        let since = min(max(totalChars, 0), emitted)
        // The retained tail starts at `emitted - tail.count` in absolute
        // offset terms (tail holds exactly the last `tail.count` chars).
        let tailStart = emitted - s.tail.count
        if since >= emitted { return ("", emitted, tailStart > 0) }
        if since >= tailStart {
            let offset = since - tailStart
            return (String(s.tail.suffix(s.tail.count - offset)), emitted, tailStart > 0)
        }
        // The requested point has been evicted: hand back the whole tail.
        return (s.tail, emitted, true)
    }

    /// Send SIGINT to the broker's most recent background job, and drop
    /// the `kill` marker so the broker forgets it too. Foreground commands
    /// block the broker by design; background jobs are the interruptible
    /// ones. Returns false when there is nothing to interrupt.
    @discardableResult
    func interrupt(sessionId: String) async -> Bool {
        guard let s = sessions[sessionId], !s.status.isDead else { return false }
        guard s.lastBackgroundPid > 0 || s.status == .busy else { return false }
        if s.lastBackgroundPid > 0 {
            let pid = s.lastBackgroundPid
            Self.killQueue.async {
                _ = ISHShellExecutor.killProcess(pid, withSignal: 2) // SIGINT
            }
        }
        let cmd = Self.markerCommand(s, "kill")
        do {
            _ = try await ISHExecutionCoordinator.shared.execute(
                sessionId: sessionId, command: cmd, timeout: Self.inputWriteTimeout,
                ownerId: sessionId, lineCallback: { _ in }, pidCallback: { _ in })
        } catch {
            logger.warning("interrupt marker write failed: \(error)")
            return false
        }
        return true
    }

    /// Current status snapshot.
    func status(sessionId: String) -> Status {
        sessions[sessionId]?.status ?? .notStarted
    }

    /// Close the session: kill the broker process group off-main, release
    /// its executor reader context (leak guard), resume every parked
    /// waiter, and mark the session dead. Idempotent. The guest dir is
    /// cleaned on the next `ensureStarted` (restart).
    func close(sessionId: String, reason: String? = nil) {
        guard var s = sessions[sessionId] else { return }
        s.brokerTask?.cancel()
        s.brokerTask = nil
        if s.brokerPid > 0 {
            let pid = s.brokerPid
            s.brokerPid = 0
            Self.killQueue.async {
                // [T-ish-killpg-main-thread-watchdog] off-main on purpose.
                ISHShellExecutor.killProcessGroup(pid)
                // Same leak guard the coordinator's timeout path uses: a
                // killed pid would otherwise keep its reader threads
                // polling dead pipes for the process lifetime.
                ISHShellExecutor.finalizeTimedOutPid(pid)
            }
        }
        for (_, list) in s.waiters {
            for c in list {
                c.resume(returning: Poll(sequence: Int.min, completed: false, exitCode: nil,
                                         newOutput: "", note: reason ?? "session closed"))
            }
        }
        s.waiters.removeAll()
        s.hasWaiter = false
        s.status = .dead(reason ?? "closed by caller")
        sessions[sessionId] = s
        logger.info("persistent shell closed sid=\(sessionId.prefix(8)) reason=\(reason ?? "caller")")
    }

    // MARK: - Broker lifecycle

    private func startBroker(sessionId: String) async -> Bool {
        guard var s = sessions[sessionId] else { return false }
        s.status = .starting
        s.startedAt = Date()
        s.lastActivity = Date()
        s.nextSeq = 0
        s.doneSeq = -1
        sessions[sessionId] = s

        s.brokerTask = Task { [weak self] in
            // The broker runs until close() kills its group or the
            // coordinator's hard-lifetime timeout fires. We simply await
            // execute() and translate the outcome.
            let result: ISHCommandResult?
            do {
                result = try await ISHExecutionCoordinator.shared.execute(
                    sessionId: sessionId,
                    command: Self.brokerScript(key: s.key, sleepTenths: Self.brokerSleepTenths),
                    timeout: Self.maxLifetime,
                    ownerId: sessionId,
                    lineCallback: { line in
                        // The executor dispatches every line on the main
                        // queue; assume the hop, like +ISHCommand does.
                        MainActor.assumeIsolated { self?.handleBrokerLine(line, sessionId: sessionId) }
                    },
                    pidCallback: { pid in
                        // pidCallback fires from the coordinator's actor
                        // context, NOT the main queue — hop explicitly.
                        Task { @MainActor [weak self] in
                            self?.noteBrokerPid(pid, sessionId: sessionId)
                        }
                    }
                )
            } catch {
                result = nil
            }
            guard let result else {
                // execute() threw (kernel not booted, cancellation, …).
                await self?.brokerDied(sessionId, reason: "broker launch threw")
                return
            }
            if result.exitCode == 0 {
                // The broker loop never exits by itself; a clean exit means
                // close() (or a user Stop) killed the group.
                await self?.brokerDied(sessionId, reason: "broker exited")
            } else {
                await self?.brokerDied(sessionId, reason: "broker exited with code \(result.exitCode) (hard lifetime, kernel stop, or user stop)")
            }
        }

        return await awaitBrokerReady(sessionId: sessionId)
    }

    private func awaitBrokerReady(sessionId: String) async -> Bool {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let st = sessions[sessionId]?.status {
                if st.isRunningOrBusy { return true }
                if st.isDead { return false }
            }
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
        }
        upsertStatus(sessionId, .dead("broker did not report READY within 15s"))
        return false
    }

    /// Re-create the guest dir + broker after a dead session.
    private func restart(sessionId: String, _ s: inout Session) async -> Bool {
        let clean = "rm -rf \(s.dir); mkdir -p \(s.dir)/in"
        do {
            _ = try await ISHExecutionCoordinator.shared.execute(
                sessionId: sessionId, command: clean, timeout: Self.inputWriteTimeout,
                ownerId: sessionId, lineCallback: { _ in }, pidCallback: { _ in })
        } catch {
            logger.warning("session restart cleanup failed: \(error)")
        }
        s.brokerTask?.cancel()
        s.brokerTask = nil
        s.brokerPid = 0
        s.nextSeq = 0
        s.doneSeq = -1
        s.lastExitCode = nil
        s.lastBackgroundPid = 0
        s.tail = ""
        s.totalEmitted = 0
        s.tailEvicted = false
        s.waiters.removeAll()
        s.hasWaiter = false
        sessions[sessionId] = s
        return await startBroker(sessionId: sessionId)
    }

    private func noteBrokerPid(_ pid: Int32, sessionId: String) {
        guard var s = sessions[sessionId] else { return }
        if pid > 0 {
            s.brokerPid = pid
            sessions[sessionId] = s
        } else if !s.status.isDead {
            // pid 0 = the coordinator abandoned the execution (user Stop).
            // Never overwrite an already-dead status (a lifetime timeout
            // also surfaces as a pid-0 on some paths).
            s.status = .dead("broker stopped by user")
            sessions[sessionId] = s
        }
    }

    private func brokerDied(_ sessionId: String, reason: String) {
        guard var s = sessions[sessionId] else { return }
        s.brokerTask = nil
        s.brokerPid = 0
        s.status = .dead(reason)
        for (_, list) in s.waiters {
            for c in list {
                c.resume(returning: Poll(sequence: Int.min, completed: false, exitCode: nil,
                                         newOutput: "", note: "broker died: \(reason)"))
            }
        }
        s.waiters.removeAll()
        s.hasWaiter = false
        sessions[sessionId] = s
        logger.warning("persistent shell broker died sid=\(sessionId.prefix(8)): \(reason)")
    }

    // MARK: - Input / output / sentinel plumbing

    private func nextSeq(of sessionId: String) -> Int {
        sessions[sessionId]?.nextSeq ?? 0
    }

    /// Write `in/<seq>.tmp` then atomically rename to `in/<seq>` so the
    /// broker never sees a half-written line.
    private func queueInput(sessionId: String, seq: Int, line: String) async throws {
        guard var s = sessions[sessionId], !s.status.isDead else {
            throw Errors.SessionUnavailable(reason: "session is dead")
        }
        // The API is "send a line": strip newlines so the broker's
        // line-based read and our sequence lockstep stay intact.
        let clean = line.replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
        let quoted = Self.quoteForShell(clean)
        let cmd = Self.inputCommand(dir: s.dir, seq: seq, quoted: quoted)
        let result = try await ISHExecutionCoordinator.shared.execute(
            sessionId: sessionId, command: cmd, timeout: Self.inputWriteTimeout,
            ownerId: sessionId, lineCallback: { _ in }, pidCallback: { _ in })
        // execute() hands back an error-shaped result (exit -1, "Error: …")
        // when the guest spawn itself fails — treat that as a failure too.
        guard result.exitCode == 0 else {
            throw Errors.SendFailed(detail: "guest input write failed (exit \(result.exitCode)): \(result.output)")
        }
        s.nextSeq = seq + 1
        s.lastActivity = Date()
        sessions[sessionId] = s
        logger.info("send seq=\(seq) sid=\(sessionId.prefix(8)) line=\(clean.prefix(60))")
    }

    /// Translate one broker output line into ring-buffer + status updates
    /// and resume any waiters whose DONE sentinel just landed.
    private func handleBrokerLine(_ line: String, sessionId: String) {
        guard var s = sessions[sessionId] else { return }
        s.lastActivity = Date()

        if line == "\(Self.sentinel) READY" {
            if case .starting = s.status { s.status = .running }
        } else if line.hasPrefix("\(Self.sentinel) ") {
            // Broker line formats (see brokerScript):
            //   <sentinel> <seq> START
            //   <sentinel> <seq> DONE <exit-code>
            //   <sentinel> HEARTBEAT <pid>
            let tokens = String(line.dropFirst(Self.sentinel.count + 1))
                .split(separator: " ").map(String.init)
            switch tokens.last {
            case "START":
                // A foreground command began: the broker is blocked in eval
                // until it exits.
                s.status = .busy
            case "DONE" where tokens.count >= 3:
                if let seq = Int(tokens[0]), let code = Int(tokens[2]) {
                    s.status = .running
                    s.doneSeq = max(s.doneSeq, seq)
                    s.lastExitCode = code
                    resumeWaiters(sessionId, sequence: seq, exitCode: code)
                }
            case "HEARTBEAT":
                // A background job is alive; remember its pid for interrupt().
                if tokens.count >= 2, let pid = Int32(tokens[1]) {
                    s.lastBackgroundPid = pid
                }
                s.status = .running
            default:
                break
            }
        }

        // Bounded tail: keep only the most recent ringBufferChars.
        s.tail += line + "\n"
        s.totalEmitted += line.count + 1
        if s.tail.count > Self.ringBufferChars {
            s.tail = String(s.tail.suffix(Self.ringBufferChars))
            s.tailEvicted = true
        }
        sessions[sessionId] = s
    }

    private func resumeWaiters(_ sessionId: String, sequence: Int, exitCode: Int) {
        guard var s = sessions[sessionId] else { return }
        guard let list = s.waiters.removeValue(forKey: sequence) else {
            sessions[sessionId] = s
            return
        }
        let tailText = String(s.tail.suffix(4000))
        for c in list {
            c.resume(returning: Poll(sequence: sequence, completed: true, exitCode: exitCode,
                                     newOutput: tailText, note: ""))
        }
        if s.waiters.isEmpty { s.hasWaiter = false }
        sessions[sessionId] = s
    }

    /// Timeout path for a parked waiter. Runs on the main actor, so testing
    /// membership in the `waiters` table is enough: a continuation that is
    /// not there has already been resumed by the sentinel/close path.
    private func claimWaiter(sessionId: String, sequence: Int, timeoutSeconds: TimeInterval,
                             continuation: CheckedContinuation<Poll, Never>) {
        guard var s = sessions[sessionId] else { return }
        if s.waiters[sequence]?.contains(where: { $0 == continuation }) != true {
            return
        }
        s.waiters[sequence]?.removeAll { $0 == continuation }
        if s.waiters[sequence]?.isEmpty == true {
            s.waiters[sequence] = nil
            if s.waiters.isEmpty { s.hasWaiter = false }
        }
        sessions[sessionId] = s
        logger.info("waitForCompletion timed out seq=\(sequence) sid=\(sessionId.prefix(8)) after \(Int(timeoutSeconds))s")
        continuation.resume(returning: Poll(
            sequence: sequence, completed: false, exitCode: s.lastExitCode,
            newOutput: String(s.tail.suffix(4000)),
            note: "still running after \(Int(timeoutSeconds))s — the command has NOT finished. Poll again with action=wait, or background it and use action=output."))
    }

    // MARK: - Reaper / limits

    private func sweepIdleSessions() {
        // Snapshot the keys: close() mutates the table mid-sweep.
        for sid in Array(sessions.keys) {
            guard let s = sessions[sid] else { continue }
            if s.status.isDead || s.hasWaiter { continue } // a parked wait pins the session
            let idle = Date().timeIntervalSince(s.lastActivity)
            if idle >= Self.idleTimeout {
                logger.info("reaping idle persistent shell sid=\(sid.prefix(8)) idle=\(Int(idle))s")
                close(sessionId: sid, reason: "idle timeout (\(Int(Self.idleTimeout / 60)) min)")
            }
        }
    }

    private func lruIdleSession(excluding sid: String) -> String? {
        sessions
            .filter { $0.key != sid && !$0.value.status.isDead && !$0.value.hasWaiter }
            .min { $0.value.lastActivity < $1.value.lastActivity }?
            .key
    }

    private func upsertStatus(_ sessionId: String, _ status: Status) {
        if var s = sessions[sessionId] {
            s.status = status
            sessions[sessionId] = s
        } else {
            sessions[sessionId] = Session(key: Self.key(for: sessionId), status: status)
        }
    }

    // MARK: - Guest scripts & helpers

    /// The long-lived broker. Runs forever until close() (or the executor's
    /// hard-lifetime timeout) kills it. Plain POSIX/ash only — no bashisms,
    /// no FIFOs (the iSH kernel has none).
    private static func brokerScript(key: String, sleepTenths: Int) -> String {
        """
        d=/tmp/minis-ps/\(key)
        rm -rf $d
        mkdir -p $d/in
        echo "\(sentinel) READY"
        m=0
        cpid=
        hb=0
        while :; do
          sleep 0.\(sleepTenths)
          if [ -f $d/kill ]; then
            rm -f $d/kill
            if [ -n "$cpid" ] && kill -INT $cpid 2>/dev/null; then :; else cpid=; fi
          fi
          if [ -n "$cpid" ]; then
            if kill -0 $cpid 2>/dev/null; then
              hb=$((hb+1))
              if [ $hb -ge 40 ]; then hb=0; echo "\(sentinel) HEARTBEAT $cpid"; fi
            else
              cpid=
              hb=0
            fi
          fi
          [ -f $d/in/$m ] || continue
          c=$(cat $d/in/$m)
          rm -f $d/in/$m
          echo "\(sentinel) $m START"
          eval "$c"
          code=$?
          cpid=$!
          echo "\(sentinel) $m DONE $code"
          m=$((m+1))
        done
        """
    }

    /// Host-side input write: `in/<seq>.tmp` → atomic `mv` to `in/<seq>`,
    /// so the broker's poller only ever sees a complete file.
    private static func inputCommand(dir: String, seq: Int, quoted: String) -> String {
        "d=\(dir); [ -d $d/in ] || exit 3; printf '%s' \(quoted) > $d/in/\(seq).tmp && mv $d/in/\(seq).tmp $d/in/\(seq)"
    }

    private static func markerCommand(_ s: Session, _ name: String) -> String {
        "d=\(s.dir); [ -d $d ] && { : > $d/\(name); }"
    }

    /// Single-quote a string for embedding in a guest sh command: `'`
    /// becomes `'\''` (close, escaped quote, reopen). NUL cannot occur in a
    /// Swift String, so nothing else needs escaping.
    private static func quoteForShell(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Sanitize a chat session id into a guest-path-safe key. Session ids
    /// are UUIDs (hex), so this is lossless in practice; the fallback only
    /// guards against an id with no alphanumerics at all.
    static func key(for sessionId: String) -> String {
        let alnum = sessionId.unicodeScalars
            .filter { $0.value < 128 && Character.isAlphanumeric(Character($0)) }
            .map { Character($0) }
            .joined()
        let base = String(alnum.prefix(16))
        if base.isEmpty {
            return "s" + String(sessionId.utf8.count)
        }
        return "s" + base
    }
}

// MARK: - Status helpers

extension PersistentShellSession.Status: CustomStringConvertible {
    var isDead: Bool {
        if case .dead = self { return true }
        return false
    }
    var description: String {
        switch self {
        case .notStarted: return "notStarted"
        case .starting: return "starting"
        case .running: return "running"
        case .busy: return "busy"
        case .dead(let reason): return "dead (\(reason))"
        }
    }
    var isRunningOrBusy: Bool {
        switch self {
        case .running, .busy: return true
        default: return false
        }
    }
    func reasonDescription() -> String {
        if case .dead(let reason) = self { return reason }
        return ""
    }
}

extension PersistentShellSession.Errors.SendFailed: LocalizedError {
    var errorDescription: String? { "persistent shell input failed: \(detail)" }
}
extension PersistentShellSession.Errors.SessionUnavailable: LocalizedError {
    var errorDescription: String? { "persistent shell unavailable: \(reason)" }
}
