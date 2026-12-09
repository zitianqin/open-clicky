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
    // The model Codex uses when none is chosen.
    let isDefault: Bool
    // Every OpenClicky turn carries screenshots, so a text-only model can't answer.
    let acceptsImageInput: Bool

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
        case isDefault
        case inputModalities
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        model = try container.decode(String.self, forKey: .model)
        displayName = try container.decode(String.self, forKey: .displayName)
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        let inputModalities = try container.decodeIfPresent([String].self, forKey: .inputModalities) ?? []
        acceptsImageInput = inputModalities.contains(Self.imageInputModality)
    }
}

extension CodexModelOption {
    // The models OpenClicky offers, in Codex's order: hidden ones go under "More
    // models", and Codex's internal models and any model that can't look at screenshots
    // are left out. The default is the model a thread without a chosen model ran, once
    // one has; until then, the one `model/list` marks.
    static func agentModelOptions(offeredFrom availableModels: [CodexModelOption], modelRunWithoutChoice: String?) -> [AgentModelOption] {
        let defaultModel = modelRunWithoutChoice ?? availableModels.first(where: \.isDefault)?.model
        return availableModels
            .filter { modelOption in
                modelOption.acceptsImageInput && !internalModelIdentifiers.contains(modelOption.model)
            }
            .map { modelOption in
                AgentModelOption(
                    value: modelOption.model,
                    displayName: modelOption.displayName,
                    isOverflow: modelOption.isHidden,
                    isDefault: modelOption.model == defaultModel
                )
            }
    }
}
