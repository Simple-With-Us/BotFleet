// Declarative registry of shipped BotFleet avatar families.
//
// Mirrors `shared/avatar-registry.ts` so adding Avatar #2 alongside TV-Face
// is a single descriptor entry plus its assets.

import Foundation

public struct AvatarFamilyDescriptor: Equatable, Identifiable, Sendable {
    public enum DeliveryFormat: String, Equatable, Sendable {
        case svgVector = "svg-vector"
        case oneFileWebP = "one-file-webp"
        case uploadedOneFile = "uploaded-one-file"
    }

    public let id: String
    public let displayName: String
    public let crop: AvatarCrop
    public let defaultRecolorable: AvatarRecolorable
    public let deliveryFormat: DeliveryFormat
    public let summary: String
    public let supportsColorSwatches: Bool
    public let supportsSituationExpressions: Bool
    public let multiGifOnlyStates: [String]
    public let skins: [String]
    public let fallbackLadder: [String]

    public init(
        id: String,
        displayName: String,
        crop: AvatarCrop,
        defaultRecolorable: AvatarRecolorable,
        deliveryFormat: DeliveryFormat,
        summary: String,
        supportsColorSwatches: Bool,
        supportsSituationExpressions: Bool,
        multiGifOnlyStates: [String],
        skins: [String],
        fallbackLadder: [String]
    ) {
        self.id = id
        self.displayName = displayName
        self.crop = crop
        self.defaultRecolorable = defaultRecolorable
        self.deliveryFormat = deliveryFormat
        self.summary = summary
        self.supportsColorSwatches = supportsColorSwatches
        self.supportsSituationExpressions = supportsSituationExpressions
        self.multiGifOnlyStates = multiGifOnlyStates
        self.skins = skins
        self.fallbackLadder = fallbackLadder
    }
}

public enum AvatarFamilyRegistry {
    public static let families: [AvatarFamilyDescriptor] = [
        AvatarFamilyDescriptor(
            id: "mascot",
            displayName: "Mascot",
            crop: .mascot,
            defaultRecolorable: .full,
            deliveryFormat: .svgVector,
            summary: "Lightweight vector bot that follows every live situation and color choice.",
            supportsColorSwatches: true,
            supportsSituationExpressions: true,
            multiGifOnlyStates: [],
            skins: [
                "green", "blue", "red", "orange", "purple", "cyan",
                "pink", "yellow", "teal", "coral", "white", "black",
            ],
            fallbackLadder: ["vector-mascot", "symbol"]
        ),
        AvatarFamilyDescriptor(
            id: "tvface",
            displayName: "TV-Face",
            crop: .tvface,
            defaultRecolorable: .shell,
            deliveryFormat: .oneFileWebP,
            summary: "Glossy CRT reference avatar using 256×256 one-file animated WebP packs under 2 MiB.",
            supportsColorSwatches: true,
            supportsSituationExpressions: true,
            multiGifOnlyStates: ["fleet", "routine", "screen", "git", "webhook"],
            skins: [
                "orange", "blue", "green", "purple", "pink", "red",
                "cyan", "yellow", "teal", "coral", "white", "black",
            ],
            fallbackLadder: ["one-file-webp", "situation-still-or-gif", "idle-shell", "mascot-or-symbol"]
        ),
    ]

    public static func family(id: String) -> AvatarFamilyDescriptor? {
        families.first { $0.id == id }
    }

    public static func family(for crop: AvatarCrop) -> AvatarFamilyDescriptor? {
        families.first { $0.crop == crop }
    }
}
