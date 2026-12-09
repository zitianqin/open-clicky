import Foundation

// A model the installed Codex offers, as listed live by app-server `model/list`
// (with hidden models included). Nothing here is hardcoded: names and the default
// both come from the CLI.
struct CodexModelOption: Sendable, Equatable, Hashable, Decodable {
    // What to pass as `model` to `thread/start`, for example "gpt-6-luna".
    let model: String
    let displayName: String
    // Codex's own picker leaves hidden models out; OpenClicky lists them under
    // "More models" (the user wants older ones such as the Terra models available).
    let isHidden: Bool
    // The model `model/list` names as Codex's default. The user's own Codex config can
    // name a different one, so this is only a guess until a thread has run without a
    // chosen model (see `agentModelOptions`).
    let isListedDefault: Bool
    // Every OpenClicky turn carries screenshots, so a text-only model can't answer.
    let acceptsImageInput: Bool
    // The `model_reasoning_effort` values the model accepts, for example "low".
    let supportedReasoningEfforts: Set<String>

    // Models `model/list` reports that are Codex's own machinery rather than something
    // to chat with. `codex-auto-review` reviews approval requests (its description
    // says so, measured on 0.167.0); the list carries no field that marks it, so it is
    // named here.
    static let internalModelIdentifiers: Set<String> = ["codex-auto-review"]

    private static let imageInputModality = "image"

    private enum CodingKeys: String, CodingKey {
        case model
        case displayName
        case isHidden = "hidden"
        case isListedDefault = "isDefault"
        case inputModalities
        case supportedReasoningEfforts
    }

    private struct ReasoningEffortOption: Decodable {
        let reasoningEffort: String
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        model = try container.decode(String.self, forKey: .model)
        displayName = try container.decode(String.self, forKey: .displayName)
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        isListedDefault = try container.decodeIfPresent(Bool.self, forKey: .isListedDefault) ?? false
        let inputModalities = try container.decodeIfPresent([String].self, forKey: .inputModalities) ?? []
        acceptsImageInput = inputModalities.contains(Self.imageInputModality)
        let reasoningEffortOptions = try container.decodeIfPresent([ReasoningEffortOption].self, forKey: .supportedReasoningEfforts) ?? []
        supportedReasoningEfforts = Set(reasoningEffortOptions.map(\.reasoningEffort))
    }
}

extension CodexModelOption {
    // Short spoken answers need little reasoning, and lower effort answers sooner.
    static let preferredReasoningEffort = "low"

    // `preferredReasoningEffort` when the model the thread will run accepts it, else
    // nil (Codex then uses the user's configured effort or the model's default). With
    // no model chosen, the thread runs the model learned from an earlier thread, or
    // else, most likely, the one `model/list` names as default.
    static func reasoningEffortToRequest(chosenModel: String?, modelRunWithoutChoice: String?, availableModels: [CodexModelOption]) -> String? {
        let modelToRun = chosenModel ?? modelRunWithoutChoice ?? availableModels.first(where: \.isListedDefault)?.model
        guard let modelOptionToRun = availableModels.first(where: { $0.model == modelToRun }),
              modelOptionToRun.supportedReasoningEfforts.contains(preferredReasoningEffort)
        else { return nil }
        return preferredReasoningEffort
    }

    // The models OpenClicky offers, in Codex's order: hidden ones go under "More
    // models", and Codex's internal models and any model that can't look at screenshots
    // are left out. Only the model a thread without a chosen model actually ran is
    // marked default: picking the default stores no choice, so marking `model/list`'s
    // guess could leave the user on a different model than the one they picked.
    static func agentModelOptions(offeredFrom availableModels: [CodexModelOption], modelRunWithoutChoice: String?) -> [AgentModelOption] {
        availableModels
            .filter { modelOption in
                modelOption.acceptsImageInput && !internalModelIdentifiers.contains(modelOption.model)
            }
            .map { modelOption in
                AgentModelOption(
                    value: modelOption.model,
                    displayName: modelOption.displayName,
                    isOverflow: modelOption.isHidden,
                    isDefault: modelOption.model == modelRunWithoutChoice
                )
            }
    }
}
