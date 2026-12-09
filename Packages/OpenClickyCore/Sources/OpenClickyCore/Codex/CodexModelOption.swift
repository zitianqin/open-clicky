import Foundation

// A model the installed Codex offers, as listed live by app-server `model/list`
// (with hidden models included). Nothing here is hardcoded: names, descriptions and
// the default all come from the CLI.
public struct CodexModelOption: Sendable, Equatable, Hashable, Decodable {
    // What to pass as `model` to `thread/start`, for example "gpt-6-luna".
    public let model: String
    public let displayName: String
    public let description: String
    // Codex's own picker leaves hidden models out; OpenClicky lists them under
    // "More models" (the user wants older ones such as the Terra models available).
    public let isHidden: Bool
    // The model Codex uses when none is chosen.
    public let isDefault: Bool
    // Every OpenClicky turn carries screenshots, so a text-only model can't answer.
    public let acceptsImageInput: Bool

    // Models `model/list` reports that are Codex's own machinery rather than something
    // to chat with. `codex-auto-review` reviews approval requests (its description
    // says so, measured on 0.167.0); the list carries no field that marks it, so it is
    // named here.
    static let internalModelIdentifiers: Set<String> = ["codex-auto-review"]

    private static let imageInputModality = "image"

    private enum CodingKeys: String, CodingKey {
        case model
        case displayName
        case description
        case isHidden = "hidden"
        case isDefault
        case inputModalities
    }

    public init(model: String, displayName: String, description: String, isHidden: Bool, isDefault: Bool, acceptsImageInput: Bool) {
        self.model = model
        self.displayName = displayName
        self.description = description
        self.isHidden = isHidden
        self.isDefault = isDefault
        self.acceptsImageInput = acceptsImageInput
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        model = try container.decode(String.self, forKey: .model)
        displayName = try container.decode(String.self, forKey: .displayName)
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        let inputModalities = try container.decodeIfPresent([String].self, forKey: .inputModalities) ?? []
        acceptsImageInput = inputModalities.contains(Self.imageInputModality)
    }
}

// The Codex models OpenClicky offers, split the way the panel's picker shows them.
public struct CodexModelPickerSections: Sendable, Equatable {
    // Listed directly, in Codex's order.
    public let primaryModels: [CodexModelOption]
    // Under "More models".
    public let moreModels: [CodexModelOption]

    // Leaves out Codex's internal models and any model that can't look at screenshots.
    public init(availableModels: [CodexModelOption]) {
        let offeredModels = availableModels.filter { modelOption in
            modelOption.acceptsImageInput && !CodexModelOption.internalModelIdentifiers.contains(modelOption.model)
        }
        primaryModels = offeredModels.filter { !$0.isHidden }
        moreModels = offeredModels.filter(\.isHidden)
    }
}
