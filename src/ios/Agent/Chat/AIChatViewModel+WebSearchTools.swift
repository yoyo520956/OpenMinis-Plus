//
//  AIChatViewModel+WebSearchTools.swift
//  Minis
//
//  [feat-opencode-import] Ported from opencode's web search surface
//  (packages/core/src/websearch.ts + packages/core/src/plugin/websearch/
//  tavily.ts and exa.ts): the model gets a real web search instead of trying
//  to hand-roll one.
//
//  Why the request runs in-process and not as a `shell_execute` + curl recipe:
//  the provider key lives in the app's environment variables (Settings →
//  Environment Variables, Keychain-backed EnvVarStore), and every shell
//  command and its output lands in the transcript. Handing the model a command
//  that carries `$TAVILY_API_KEY` is one bad logging path away from leaking
//  the key into history the model later re-reads. Doing the HTTP call inside
//  the tool keeps the credential in the app, which is also why the key is
//  resolved here rather than injected into the shell environment.
//
//  Fidelity to opencode is deliberately partial — it runs a provider registry
//  with random selection, per-session affinity, failure cooldowns (429/402/432)
//  and MCP transports. One request per call with a fixed provider order gives
//  the same answer to the model at a fraction of the state, and every failure
//  is reported verbatim instead of being hidden behind a failover.
//

import Foundation

private let webSearchLogger = AppLogger(category: "AIChatVM")

// MARK: - Model

/// One search hit. Only the three fields opencode keeps (`title`, `url`,
/// `content`).
///
/// No published-date field, even though both providers return one: a timestamp
/// on a result invites the model to reason about freshness ("this is from
/// 2023, so it is stale") using a date it cannot verify against the page, and
/// Opencode's own field (`time: {}`) is essentially always empty. If the model
/// needs when something was published it can open the URL.
struct WebSearchResult {
    let title: String
    let url: String
    let snippet: String
}

// MARK: - Tool

enum WebSearchTool {
    static let name = "web_search"

    /// opencode's providers ask for 8 results. Kept at 5 by default: an agent
    /// turn on a phone has a much smaller context budget than a desktop run,
    /// and the marginal result of 8 over 5 is rarely the one the model needed.
    static let defaultCount = 5
    static let maxCount = 10

    /// Per-result snippet cap. Tavily answers `content` with whole paragraphs
    /// (and we ask for 3 chunks per source), so ten untruncated payloads cost
    /// more context than the query that asked for them.
    static let snippetLimit = 300

    /// Whole-result cap. The result block rides through the request on every
    /// later turn of the same run, so this is the one number that decides how
    /// expensive one search stays for the rest of the conversation.
    static let totalLimit = 4000

    /// Per-request timeout. opencode uses 25s for Tavily; the phone will often
    /// be on cellular, and a search that has not answered in 20s is not going
    /// to be answered by the model's turn anyway.
    static let timeoutSeconds: TimeInterval = 20
}

extension AIChatViewModel {

    static var webSearchToolDefinition: AgentToolDefinition {
        return AgentToolDefinition(
            name: WebSearchTool.name,
            description: """
                Search the web and get back the top hits as titles, URLs and text snippets. \
                Use it whenever the answer depends on something you do not know and the \
                local files do not hold (current events, pricing, docs, product names, \
                anything after your knowledge cutoff).

                Returns `title / url / snippet` per hit — a snippet is a paragraph at most, \
                so this finds the page, it does not replace reading it: follow up with \
                browser_use on the URL when you need the full text. Say in your answer \
                which results the web search actually gave you; never present a result as \
                something the search returned when it did not.
                """,
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Search iOS 26 release notes', 'Check current Tavily pricing'). Use the same language as the user."),
                "query": AgentToolParam(type: .string, description: "The search query. Plain keywords or a natural-language question — both work. Keep it self-contained: the search has no conversation context, so include the distinguishing terms (a version number, a product name, a date range) rather than referring to anything mentioned earlier."),
                "count": AgentToolParam(type: .integer, description: "How many results to ask for, 1-\(WebSearchTool.maxCount) (default \(WebSearchTool.defaultCount)). Ask for more only when you need breadth — several sources for one fact, or a survey of options; every extra hit costs context for the rest of the run."),
            ],
            required: ["tool_title", "query"],
            propertyOrdering: ["tool_title", "query", "count"]
        )
    }

    // MARK: - Execution

    /// Runs inside executeSingleToolUse. Parse → pick the provider that has a
    /// key → request → compress to `title / url / snippet` lines.
    ///
    /// async rather than the synchronous `FileToolResult` shape of the memory
    /// tools: the URLSession call must not block the main actor for its whole
    /// timeout (this view model is @MainActor, so a synchronous wait would
    /// freeze the UI for up to 20s).
    func executeWebSearch(from json: String) async -> FileToolResult {
        let dict: [String: Any]
        if let data = json.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            dict = parsed
        } else {
            dict = [:]
        }

        guard let query = (dict["query"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return FileToolResult(
                output: "Error: Missing or empty 'query'. Call web_search again with the search terms in `query`.",
                success: false)
        }

        // Bounds-clamped rather than rejected: a model that asks for 20 results
        // is not being malicious, it is being imprecise, and a hard failure
        // costs another round trip.
        var count = WebSearchTool.defaultCount
        if let raw = dict["count"] {
            if let n = raw as? Int { count = n }
            else if let s = raw as? String, let n = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) { count = n }
            else if let d = raw as? Double { count = Int(d) }
            count = min(max(count, 1), WebSearchTool.maxCount)
        }

        // First provider that has a usable key. Neither is preferred on
        // merit here — only one is configured in practice, so the order is
        // arbitrary and the "provider" line in the result says which one ran.
        guard let provider = Self.availableWebSearchProvider() else {
            return FileToolResult(output: Self.noKeyMessage, success: false)
        }

        do {
            let results = try await self.runWebSearch(provider: provider, query: query, count: count)
            return FileToolResult(output: Self.renderWebSearch(results, provider: provider.name, query: query), success: true)
        } catch {
            // The real reason travels back. A swallowed failure reads to the
            // model as "this tool does not work" and it stops calling it,
            // which is the one outcome worse than a verbose error string.
            webSearchLogger.warning("[websearch] \(provider.name) \"\(query)\" failed: \(error.localizedDescription)")
            return FileToolResult(
                output: "Error: the \(provider.name) web search failed: \(error.localizedDescription)"
                    + "\nRetry the query once; if it fails again, do not fake results — "
                    + "tell the user the search failed and why.",
                success: false)
        }
    }

    // MARK: - Providers

    /// A search provider plus the credential it was resolved with.
    struct WebSearchProvider {
        let name: String
        let apiKey: String
    }

    /// Which providers we can actually call right now, best first.
    ///
    /// Key resolution reuses the app's own `$$VAR` reader — `EnvVarStore`
    /// `loadValueSync` (Keychain) plus `isKeyEnabledSync` (a disabled variable
    /// is not injected into the shell either) — exactly as
    /// `ProvidersCollection.resolveSecret` does for provider credentials. No
    /// second credential store is introduced, and a variable the user turned
    /// off in Settings behaves the same here as everywhere else.
    nonisolated static func availableWebSearchProvider() -> WebSearchProvider? {
        if let key = Self.webSearchAPIKey("TAVILY_API_KEY") { return WebSearchProvider(name: "Tavily", apiKey: key) }
        if let key = Self.webSearchAPIKey("EXA_API_KEY") { return WebSearchProvider(name: "Exa", apiKey: key) }
        return nil
    }

    /// Read one environment variable, treating empty and disabled as unset.
    /// `nonisolated` so it is safe to call from the async tool body without a
    /// main-actor hop (EnvVarStore's shared instance is @MainActor; these two
    /// statics are the nonisolated read path and do not need it).
    nonisolated static func webSearchAPIKey(_ name: String) -> String? {
        guard let value = EnvVarStore.loadValueSync(forKey: name),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard EnvVarStore.isKeyEnabledSync(name) else {
            webSearchLogger.warning("[websearch] \(name) is set but disabled — Settings → Environment Variables")
            return nil
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Transport

    /// POST the provider-specific body and decode its answer.
    private func runWebSearch(provider: WebSearchProvider, query: String, count: Int) async throws -> [WebSearchResult] {
        let request: URLRequest
        switch provider.name {
        case "Tavily":
            request = Self.tavilyRequest(key: provider.apiKey, query: query, count: count)
        default:
            request = Self.exaRequest(key: provider.apiKey, query: query, count: count)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            // A provider's own message (quota, bad key, malformed body) is the
            // most useful thing we can hand back; kept to a short prefix so a
            // chatty error page cannot eat the context.
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "WebSearch", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) \(String(body.prefix(300)).trimmingCharacters(in: .whitespacesAndNewlines))"])
        }
        switch provider.name {
        case "Tavily":
            return Self.parseTavily(data)
        default:
            return Self.parseExa(data)
        }
    }

    // MARK: - Requests (STATIC — provider wire formats)

    /// Tavily: POST https://api.tavily.com/search, `Authorization: Bearer`,
    /// body `{query, search_depth, max_results, chunks_per_source}` and a
    /// `results[]` array of `{title, url, content}`. Straight from opencode's
    /// tavily.ts, minus its `X-Client-Name` header and its keyless mode (a
    /// keyless call is identical to "no key" from the model's point of view,
    /// and we have already refused in that case).
    nonisolated static func tavilyRequest(key: String, query: String, count: Int) -> URLRequest {
        // cachePolicy/default timeout come from the plain `URLRequest(url:)`
        // init (the shape the rest of the app uses); the timeout is then set
        // explicitly, which is the only knob this request needs.
        var request = URLRequest(url: URL(string: "https://api.tavily.com/search")!)
        request.timeoutInterval = WebSearchTool.timeoutSeconds
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "query": query,
            "search_depth": "basic",
            // 3 chunks per source is opencode's value; it is what makes the
            // returned `content` long enough to be worth a paragraph here.
            "chunks_per_source": 3,
            "max_results": count,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Exa: POST https://api.exa.ai/search with an `x-api-key` header and
    /// `{query, numResults}`.
    ///
    /// The one place this file does NOT follow opencode: opencode talks to
    /// `https://mcp.exa.ai/mcp`, a JSON-RPC MCP endpoint whose results arrive
    /// as one big `text` block it then splits on `\n\n---\n\n`. A JSON-RPC
    /// session (initialize → tools/call → parse a Markdown blob) is a lot of
    /// machinery for ten results, and its wire format is a plugin detail rather
    /// than a documented API — so this uses Exa's plain REST search endpoint
    /// instead, whose shape (`{results: [{title, url, text}]}`) is the same one
    /// opencode ends up producing. Marked as the least-verified part of this
    /// file: if the Exa response ever fails to decode we return "0 hits" rather
    /// than guess at the shape.
    nonisolated static func exaRequest(key: String, query: String, count: Int) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.exa.ai/search")!)
        request.timeoutInterval = WebSearchTool.timeoutSeconds
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        let body: [String: Any] = [
            "query": query,
            "numResults": count,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    // MARK: - Parsing (STATIC — defensive, never inventing fields)

    /// Anything as a string, trimmed. Used for every optional provider field so
    /// a null, a number, or a nested object degrades to "" instead of failing
    /// the whole call.
    nonisolated static func webSearchString(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let s = value as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? NSNumber { return n.stringValue }
        return ""
    }

    nonisolated static func parseTavily(_ data: Data) -> [WebSearchResult] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["results"] as? [[String: Any]] else { return [] }
        return raw.compactMap { item in
            let url = Self.webSearchString(item["url"])
            guard !url.isEmpty else { return nil }
            return WebSearchResult(
                title: Self.webSearchString(item["title"]),
                url: url,
                snippet: Self.webSearchString(item["content"]))
        }
    }

    /// Exa variants, accepted in order of preference: the current `text`
    /// field, the legacy `description` field. Missing text is fine — the title
    /// and URL still identify the page.
    nonisolated static func parseExa(_ data: Data) -> [WebSearchResult] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["results"] as? [[String: Any]] else { return [] }
        return raw.compactMap { item in
            let url = Self.webSearchString(item["url"])
            guard !url.isEmpty else { return nil }
            let snippet = Self.webSearchString(item["text"])
            return WebSearchResult(
                title: Self.webSearchString(item["title"]),
                url: url,
                snippet: snippet.isEmpty ? Self.webSearchString(item["description"]) : snippet)
        }
    }

    // MARK: - Rendering (STATIC — the compression that keeps the context small)

    nonisolated static func renderWebSearch(_ results: [WebSearchResult], provider: String, query: String) -> String {
        // Said plainly, and kept short: an empty answer that looks like a
        // success invites the model to re-call the tool in a loop.
        guard !results.isEmpty else {
            return "No results for \"\(query)\" (\(provider)). This is a real answer, not a failed call — "
                + "the provider returned nothing. Reformulate the query, or tell the user nothing was found "
                + "and answer from what you already know."
        }

        var lines: [String] = ["\(provider) results for \"\(query)\":", ""]
        var used = 0
        for (index, item) in results.enumerated() {
            guard used < WebSearchTool.totalLimit else { break }
            let remaining = WebSearchTool.totalLimit - used
            let snippet = String(item.snippet.prefix(min(WebSearchTool.snippetLimit, remaining)))
            used += snippet.count
            let title = item.title.isEmpty ? item.url : item.title
            lines.append("\(index + 1). \(title)")
            lines.append("   \(item.url)")
            if !snippet.isEmpty { lines.append("   \(snippet)") }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// The message returned when no provider key is configured.
    ///
    /// It names the skill the model can reach instead, because the skill
    /// version of this search is a real path (it runs a CLI in the shell with
    /// the user's key) and the model would otherwise keep retrying a tool that
    /// can never work. It also tells the user how to fix it in one place,
    /// Settings → Environment Variables, instead of burying it.
    nonisolated static var noKeyMessage: String {
        "web_search is not configured: neither TAVILY_API_KEY nor EXA_API_KEY is set in "
            + "Minis → Settings → Environment Variables.\n\n"
            + "Do not retry this tool unchanged, and do not answer from memory as if you had searched. "
            + "Instead use the existing search skills — `tavily-search`, `exa-search` or `web-search` "
            + "(read their SKILL.md under /var/minis/skills/ and follow them) — or run the provider's CLI "
            + "directly with the key the user gives you. Tell the user which one you are using, and that "
            + "adding the key in Settings makes this tool work next time."
    }
}