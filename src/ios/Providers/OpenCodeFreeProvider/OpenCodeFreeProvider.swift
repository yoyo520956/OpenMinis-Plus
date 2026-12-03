//
//  OpenCodeFreeProvider.swift
//  Minis
//
//  Built-in OpenCode free-model provider.
//
//  OpenCode runs a public, no-account, no-OAuth inference gateway that speaks
//  the OpenAI Chat Completions dialect:
//
//      https://opencode.ai/inference/openai/v1     Authorization: Bearer public
//
//  The literal key `public` is OpenCode's own anonymous tier (their client
//  fills it in when the user has no key), not a bypass. Paywalled models answer
//  401 "Missing API key." and anything other than `public` answers
//  401 "Invalid credential", so there is no grey area: the key must be exactly
//  `public`.
//
//  "Free" here is a promotional quota, not an entitlement:
//    * the quota is counted PER NETWORK (per egress IP), not per account —
//      OpenCode's own UI says "Free usage is counted per network, not per
//      session";
//    * when it is exhausted the gateway returns 429 with `retry-after`
//      (~22h observed) for every model at once.
//  So this is wired in as an EXTRA source, never as a replacement for the
//  user's own providers, and never as something the UI promises will work.
//
//  The model list is ALWAYS fetched from the gateway at runtime. The catalogue
//  churns hard (45 of the 55 models that were ever free are already deprecated
//  and some still listed ones 400), so a hardcoded list would go stale on its
//  first day — a baked list would show models that no longer exist and hide
//  ones that just shipped. Only the GATEWAY is baked in; its contents are not.
//

import Foundation

/// Identity of the built-in OpenCode free gateway.
enum OpenCodeFreeProvider {
    /// The gateway's OpenAI-compatible base URL. Already carries `/v1`, so
    /// `appendV1Suffix` must be false (Minis strips a trailing `/v1` and
    /// re-appends it, which would work out the same, but being explicit keeps
    /// the stored value honest).
    static let baseURL = "https://opencode.ai/inference/openai/v1"

    /// OpenCode's anonymous-tier key.
    static let apiKey = "public"

    /// Stable id so the seeded instance is recognisable across launches and
    /// reinstalls (a random UUID would leak a duplicate on every fresh install).
    static let instanceID = "opencode-free-builtin"

    static let label = "OpenCode 免费模型"

    /// Criteria for a usable free CHAT model, all read from the gateway's own
    /// `/v1/models` response. Every one of these matters:
    ///   - `type == "chat"`                    drops realtime/transcription/image/video
    ///   - `recommended_api == "chat-completions"`
    ///   - `api.chat-completions.base_url` == our base URL (grok's image/video
    ///     models live under `inference/xai/v1` and must not be offered here)
    ///   - input AND output price both 0       drops everything paywalled
    enum Filter {
        static let chatType = "chat"
        static let recommendedAPI = "chat-completions"
    }

    /// One model as advertised by the gateway.
    struct GatewayModel: Codable, Hashable, Identifiable {
        let id: String
        var name: String
        var contextLength: Int?
        var supportsTools: Bool
        var supportsReasoning: Bool

        /// Displayed in the model list.
        var subtitle: String {
            var parts: [String] = []
            if let contextLength, contextLength > 0 {
                parts.append("\(contextLength / 1000)K")
            }
            if supportsReasoning { parts.append("推理") }
            if supportsTools { parts.append("工具") }
            return parts.isEmpty ? "免费" : "免费 · " + parts.joined(separator: " · ")
        }
    }

    /// The decoded `/v1/models` envelope.
    private struct ModelsResponse: Codable {
        var data: [RawModel]
        struct RawModel: Codable {
            var id: String
            var name: String?
            var type: String?
            var recommended_api: String?
            var cost: Cost?
            var limit: Limit?
            var capabilities: Capabilities?
            struct Cost: Codable {
                var text: Modality?
                struct Modality: Codable {
                    var input: Price?
                    var output: Price?
                    struct Price: Codable {
                        var price: Double?
                    }
                }
            }
            struct Limit: Codable { var context: Int? }
            struct Capabilities: Codable {
                var tools: Tools?
                var reasoning: Reasoning?
                struct Tools: Codable { var supported: Bool? }
                struct Reasoning: Codable { var supported: Bool? }
            }
        }
    }

    /// Fetch the currently-free chat models.
    ///
    /// Returns an empty array on any transport failure, so a dead gateway or an
    /// exhausted-quota 429 degrades to "no models listed" instead of crashing or
    /// leaving stale entries behind. The caller decides whether to keep the
    /// previous list.
    static func fetchFreeModels() async -> [GatewayModel] {
        guard let url = URL(string: baseURL + "/models") else { return [] }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(ModelsResponse.self, from: data)
        else { return [] }

        var out: [GatewayModel] = []
        var seen = Set<String>()
        for raw in decoded.data {
            guard !seen.contains(raw.id) else { continue }
            if raw.type != Filter.chatType { continue }
            if raw.recommended_api != Filter.recommendedAPI { continue }
            guard let api = gatewayBase(raw) else { continue }
            if api != baseURL { continue }
            guard let input = raw.cost?.text?.input?.price,
                  let output = raw.cost?.text?.output?.price,
                  input == 0, output == 0
            else { continue }
            seen.insert(raw.id)
            out.append(GatewayModel(
                id: raw.id,
                name: raw.name ?? raw.id,
                contextLength: raw.limit?.context,
                supportsTools: raw.capabilities?.tools?.supported ?? false,
                supportsReasoning: raw.capabilities?.reasoning?.supported ?? false
            ))
        }
        // Stable order so the list does not reshuffle between refreshes.
        return out.sorted { $0.id < $1.id }
    }

    /// `api.chat-completions.base_url` as the gateway spells it.
    private static func gatewayBase(_ raw: ModelsResponse.RawModel) -> String? {
        guard let blob = try? JSONEncoder().encode(raw),
              let json = try? JSONSerialization.jsonObject(with: blob) as? [String: Any],
              let api = json["api"] as? [String: Any],
              let chat = api["chat-completions"] as? [String: Any],
              let base = chat["base_url"] as? String
        else { return nil }
        return base
    }
}