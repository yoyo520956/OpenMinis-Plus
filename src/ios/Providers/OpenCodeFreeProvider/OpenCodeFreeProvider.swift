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
//  Parsing is done with JSONSerialization on purpose: the response carries a
//  per-protocol `api` object whose keys differ per model (chat-completions,
//  live, transcriptions, images, videos), and a hand-written Codable shape
//  would have to enumerate all of them or silently drop the field that decides
//  whether a model is usable here.
//

import Foundation

/// Identity of the built-in OpenCode free gateway.
enum OpenCodeFreeProvider {
    /// The gateway's OpenAI-compatible base URL. Already carries `/v1`, so
    /// `appendV1Suffix` must be false.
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
        static let chatCompletionsKey = "chat-completions"
        static let recommendedAPI = "chat-completions"
        static let baseURLKey = "base_url"
        static let inputZero: Double = 0
        static let outputZero: Double = 0
    }

    /// One model as advertised by the gateway.
    struct GatewayModel: Identifiable, Hashable {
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
              let root = try? JSONSerialization.jsonObject(with: data),
              let dict = root as? [String: Any],
              let rows = dict["data"] as? [[String: Any]]
        else { return [] }

        var out: [GatewayModel] = []
        var seen = Set<String>()
        for row in rows {
            guard let id = row["id"] as? String, !seen.contains(id) else { continue }

            if (row["type"] as? String) != Filter.chatType { continue }
            if (row["recommended_api"] as? String) != Filter.recommendedAPI { continue }

            // api.chat-completions.base_url must be this gateway (grok's
            // image/video families are served from inference/xai/v1).
            guard let api = row["api"] as? [String: Any],
                  let chat = api[Filter.chatCompletionsKey] as? [String: Any],
                  (chat[Filter.baseURLKey] as? String) == baseURL
            else { continue }

            // cost.text.{input,output}.price must both be 0. A missing or
            // non-numeric price is treated as "not free", never as zero.
            guard isFree(row["cost"]) else { continue }

            seen.insert(id)
            out.append(GatewayModel(
                id: id,
                name: (row["name"] as? String) ?? id,
                contextLength: (row["limit"] as? [String: Any])?["context"] as? Int,
                supportsTools: ((row["capabilities"] as? [String: Any])?["tools"] as? [String: Any])?["supported"] as? Bool ?? false,
                supportsReasoning: ((row["capabilities"] as? [String: Any])?["reasoning"] as? [String: Any])?["supported"] as? Bool ?? false
            ))
        }
        // Stable order so the list does not reshuffle between refreshes.
        return out.sorted { $0.id < $1.id }
    }

    /// true only when both the input and the output text price decode as
    /// numeric zero.
    private static func isFree(_ cost: Any?) -> Bool {
        guard let text = (cost as? [String: Any])?["text"] as? [String: Any] else { return false }
        let input = (text["input"] as? [String: Any])?["price"] as? Double
            ?? ((text["input"] as? [String: Any])?["price"] as? Int).map(Double.init)
        let output = (text["output"] as? [String: Any])?["price"] as? Double
            ?? ((text["output"] as? [String: Any])?["price"] as? Int).map(Double.init)
        guard let input, let output else { return false }
        return input == Filter.inputZero && output == Filter.outputZero
    }
}