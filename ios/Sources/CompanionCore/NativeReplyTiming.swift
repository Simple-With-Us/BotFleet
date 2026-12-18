/// Timing and engine-reported usage captured when a native bot reply settles.
public struct NativeReplyTiming: Codable, Hashable, Sendable {
    public let elapsedMS: Int
    public let firstTextMS: Int?
    public let attempts: Int
    /// Optional engine-reported snapshots, which may be session totals.
    public let reportedInputTokens: Int?
    public let reportedOutputTokens: Int?

    init?(
        elapsedMS: Int,
        firstTextMS: Int?,
        attempts: Int,
        reportedInputTokens: Int?,
        reportedOutputTokens: Int?
    ) {
        guard elapsedMS >= 0, attempts > 0 else { return nil }
        if let firstTextMS, !(0...elapsedMS).contains(firstTextMS) { return nil }

        self.elapsedMS = elapsedMS
        self.firstTextMS = firstTextMS
        self.attempts = attempts
        self.reportedInputTokens = reportedInputTokens.flatMap { $0 >= 0 ? $0 : nil }
        self.reportedOutputTokens = reportedOutputTokens.flatMap { $0 >= 0 ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey {
        case elapsedMS, firstTextMS, attempts, reportedInputTokens, reportedOutputTokens
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let timing = try Self(
            elapsedMS: fields.decode(Int.self, forKey: .elapsedMS),
            firstTextMS: fields.decodeIfPresent(Int.self, forKey: .firstTextMS),
            attempts: fields.decode(Int.self, forKey: .attempts),
            reportedInputTokens: try? fields.decode(Int.self, forKey: .reportedInputTokens),
            reportedOutputTokens: try? fields.decode(Int.self, forKey: .reportedOutputTokens)
        ) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid native reply timing."
            ))
        }
        self = timing
    }
}
