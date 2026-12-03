//
//  OpenCodeFreeSeeding.swift
//  Minis
//
//  Seeds the built-in OpenCode free gateway as a system provider instance.
//
//  Requirements this satisfies:
//    * the instance must exist the first time the user opens the app, with no
//      setup steps — that is what "进软件就可以使用" means here;
//    * the user must NOT be able to delete or edit it (no stray instances if
//      they clear their config, and no accidental key edits);
//    * it must never silently disappear, so re-seeding is idempotent and runs
//      on every store init, not just first launch.
//
//  The model list is intentionally NOT seeded: see OpenCodeFreeProvider.swift
//  for why a baked list would go stale on its first day.
//

import Foundation

extension ProviderInstance {
    /// True for instances Minis itself created (currently: the OpenCode free
    /// gateway). System instances are hidden from delete/edit affordances.
    ///
    /// Derived from the instance id rather than stored: the built-in's id is a
    /// fixed constant, so this survives reinstalls and config wipes without a
    /// new Codable key or a migration step, and it cannot get out of sync with
    /// what is actually on disk.
    var isSystemInstance: Bool {
        id == OpenCodeFreeProvider.instanceID
    }

    /// The built-in OpenCode free gateway instance.
    static var openCodeFreeBuiltin: ProviderInstance {
        ProviderInstance(
            id: OpenCodeFreeProvider.instanceID,
            label: OpenCodeFreeProvider.label,
            providerType: .openAI,
            credentialType: .apiKey,
            isEnabled: true,
            createdAt: Date(timeIntervalSince1970: 0),
            customBaseURL: OpenCodeFreeProvider.baseURL,
            appendV1Suffix: false,
            customUserAgent: nil,
            azureMode: false
        )
    }
}

/// Idempotent seeding of built-in system provider instances.
enum OpenCodeFreeSeeding {
    /// Merge the built-in instances into `instances`.
    ///
    /// Adds any that are missing and restores ones whose base URL was reset by
    /// an older build, but never removes or reorders anything the user has —
    /// in particular it will not resurrect a deleted user instance, because the
    /// only thing recognised here is the built-in's own fixed id.
    static func apply(to instances: inout [ProviderInstance]) -> Bool {
        var changed = false

        let builtin = ProviderInstance.openCodeFreeBuiltin
        if let idx = instances.firstIndex(where: { $0.id == builtin.id }) {
            // Repair an instance that survived with a wiped endpoint (e.g. a
            // config carried over from a build that shipped the model without
            // the gateway). `providerType`/`credentialType` are `let`, so a type
            // mismatch cannot be healed in place — replace the whole instance,
            // keeping the user's enabled state if they turned it off.
            let existing = instances[idx]
            if existing.providerType != builtin.providerType
                || existing.credentialType != builtin.credentialType {
                var repaired = builtin
                repaired.isEnabled = existing.isEnabled
                instances[idx] = repaired
                changed = true
            } else if existing.customBaseURL != builtin.customBaseURL {
                instances[idx].customBaseURL = builtin.customBaseURL
                instances[idx].appendV1Suffix = builtin.appendV1Suffix
                changed = true
            }
        } else {
            instances.insert(builtin, at: 0)
            changed = true
        }

        return changed
    }

    /// Persist the literal `public` key for the built-in instance if it is not
    /// stored yet. Reuses the store's own keychain path (`saveAPIKey`), so the
    /// existing lookup in `modelFetchAPIKey(for:)` and the runtime providers
    /// find it with no changes on their side.
    static func ensureAPIKey() {
        // No-op when the key is already present; the gateway rejects a missing
        // key with 401, so this must never be skipped silently.
        let existing = ProviderConfigStore.loadAPIKey(instanceId: OpenCodeFreeProvider.instanceID)
        guard existing == nil || existing?.isEmpty == true else { return }
        ProviderConfigStore.saveAPIKey(OpenCodeFreeProvider.apiKey, instanceId: OpenCodeFreeProvider.instanceID)
    }
}