import Foundation

/// The outbound worker wire contract. The credential, worker identity and
/// controller audience are bound to one explicitly supplied origin.
public actor PlacementWorkerClient: CustomReflectable {
    public struct Fence: Codable, Equatable, Sendable {
        public let controllerId: String
        public let epoch: Int

        public init(controllerId: String, epoch: Int) {
            self.controllerId = controllerId
            self.epoch = epoch
        }
    }

    public enum Capability: String, Encodable, Sendable {
        case shell, macos, desktop
    }

    public struct Admission: Encodable, Sendable {
        public var admit: Bool
        public var reason: String?

        public init(admit: Bool, reason: String? = nil) {
            self.admit = admit
            self.reason = reason
        }
    }

    public enum ReportStatus: String, Codable, Sendable {
        case completed, failed, killed, lost
    }

    public struct CommandOutput: Codable, Equatable, Sendable {
        public static let maxUTF8Bytes = 16 * 1024

        public var text: String
        public var truncated: Bool

        /// Converts a prefix of merged stdout and stderr to a reportable result.
        /// The caller reads one extra byte to detect truncation.
        static func capture(_ bytes: Data) -> Self {
            let cap = maxUTF8Bytes
            let prefix = bytes.prefix(cap)
            let raw = bytes.count > cap ? completeLines(in: prefix) : prefix
            let text = Redact.redactSecretsInText(String(decoding: raw, as: UTF8.self))
            guard text.utf8.count <= cap else {
                let lines = completeLines(in: text.utf8.prefix(cap))
                return Self(text: String(decoding: lines, as: UTF8.self), truncated: true)
            }
            return Self(text: text, truncated: bytes.count > cap)
        }

        private static func completeLines<Bytes: BidirectionalCollection>(in bytes: Bytes) -> Bytes.SubSequence
        where Bytes.Element == UInt8 {
            guard let newline = bytes.lastIndex(of: 0x0A) else {
                return bytes.prefix(0)
            }
            return bytes.prefix(through: newline)
        }
    }

    public struct Report: Codable, Sendable {
        public var jobId: String
        public var leaseId: String
        public var status: ReportStatus
        public var exitCode: Int?
        public var signal: String?
        public var endedAt: Double
        public var reason: String?
        public var output: CommandOutput?

        public init(
            jobId: String,
            leaseId: String,
            status: ReportStatus,
            exitCode: Int? = nil,
            signal: String? = nil,
            endedAt: Double,
            reason: String? = nil,
            output: CommandOutput? = nil
        ) {
            self.jobId = jobId
            self.leaseId = leaseId
            self.status = status
            self.exitCode = exitCode
            self.signal = signal
            self.endedAt = endedAt
            self.reason = reason
            self.output = output
        }

        private enum CodingKeys: String, CodingKey {
            case jobId, leaseId, status, exitCode, signal, endedAt, reason, output
        }

        public func encode(to encoder: Encoder) throws {
            var body = encoder.container(keyedBy: CodingKeys.self)
            try body.encode(jobId, forKey: .jobId)
            try body.encode(leaseId, forKey: .leaseId)
            try body.encode(status, forKey: .status)
            try body.encode(exitCode, forKey: .exitCode)
            try body.encode(signal, forKey: .signal)
            try body.encode(endedAt, forKey: .endedAt)
            try body.encodeIfPresent(reason, forKey: .reason)
            try body.encodeIfPresent(output, forKey: .output)
        }
    }

    public struct Lease: Codable, Equatable, Sendable {
        public let controller: Fence
        public let leaseId: String
        public let jobId: String
        public let host: String

        private enum CodingKeys: String, CodingKey {
            case controllerId, epoch, leaseId, jobId, host
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            controller = Fence(
                controllerId: try fields.decode(String.self, forKey: .controllerId),
                epoch: try fields.decode(Int.self, forKey: .epoch)
            )
            leaseId = try fields.decode(String.self, forKey: .leaseId)
            jobId = try fields.decode(String.self, forKey: .jobId)
            host = try fields.decode(String.self, forKey: .host)
        }

        public func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(controller.controllerId, forKey: .controllerId)
            try fields.encode(controller.epoch, forKey: .epoch)
            try fields.encode(leaseId, forKey: .leaseId)
            try fields.encode(jobId, forKey: .jobId)
            try fields.encode(host, forKey: .host)
        }
    }

    /// The controller's command payload is data for the caller.
    public struct Payload: Equatable, Sendable {
        public let command: String
        public let cwd: String
        public let timeoutMs: Double
        public let reportOutput: Bool

        init(command: String, cwd: String, timeoutMs: Double, reportOutput: Bool = false) {
            self.command = command
            self.cwd = cwd
            self.timeoutMs = timeoutMs
            self.reportOutput = reportOutput
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidConfiguration
        case invalidRequest
        case invalidResponse
        case staleFence
        case refused(status: Int)
        case inactive
        case transport
    }

    public private(set) var controller: Fence
    // A registration replaces its predecessor even within the same epoch.
    // Keep these two exchanges single-flight across URLSession suspension.
    private var exchangingRegistration = false
    // A missing receipt after a failed exchange is different from an accepted
    // registration with a legacy controller that omits the order field.
    private var registrationUnconfirmed = false
    private var heartbeatOrder: HeartbeatOrder?
    private let origin: HostOrigin
    private let credentialId: String
    private let secret: RedactedSecret
    private let workerHostId: String
    private let audience: String
    private let session: URLSession

    public nonisolated var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .class)
    }

    public init(
        origin: HostOrigin,
        credentialId: String,
        secret: RedactedSecret,
        workerHostId: String,
        audience: String,
        controller: Fence
    ) throws {
        try self.init(
            origin: origin, credentialId: credentialId, secret: secret, workerHostId: workerHostId,
            audience: audience, controller: controller, configuration: .ephemeral
        )
    }

    init(
        origin: HostOrigin,
        credentialId: String,
        secret: RedactedSecret,
        workerHostId: String,
        audience: String,
        controller: Fence,
        configuration: URLSessionConfiguration
    ) throws {
        let rawSecret = secret.exposeSecret()
        guard UUID(uuidString: credentialId)?.uuidString.lowercased() == credentialId,
              rawSecret.utf8.count == 64, rawSecret.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              Self.validWireHost(workerHostId), Self.validWireHost(audience),
              controller.controllerId == audience, (0...Self.maxWireInteger).contains(controller.epoch)
        else { throw Failure.invalidConfiguration }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = configuration.protocolClasses
        config.timeoutIntervalForRequest = configuration.timeoutIntervalForRequest
        config.timeoutIntervalForResource = configuration.timeoutIntervalForResource
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [:]

        self.origin = origin
        self.credentialId = credentialId
        self.secret = secret
        self.workerHostId = workerHostId
        self.audience = audience
        self.controller = controller
        session = URLSession(configuration: config, delegate: WorkerSessionDelegate(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func register(capabilities: [Capability], sample: HostCapacitySample) async throws -> Fence {
        try validate(sample)
        guard !exchangingRegistration else { throw Failure.invalidRequest }
        exchangingRegistration = true
        defer { exchangingRegistration = false }
        // A lost response can still have replaced the registration at the controller.
        registrationUnconfirmed = true
        heartbeatOrder = nil
        let fields = RegisterFields(capabilities: capabilities, sample: WorkerCapacitySample(value: sample))
        let reply: Reply<RegisterReply> = try await call(.register, fields)
        try requireAcceptance(reply)
        if let id = reply.body.registrationId {
            guard UUID(uuidString: id)?.uuidString.lowercased() == id else { throw Failure.invalidResponse }
            heartbeatOrder = HeartbeatOrder(registrationId: id, sequence: 0)
        }
        registrationUnconfirmed = false
        return reply.fence
    }

    public func heartbeat(leases: [String], admission: Admission, sample: HostCapacitySample) async throws -> [String] {
        try validate(sample)
        guard !exchangingRegistration, !registrationUnconfirmed, leases.allSatisfy({ !$0.isEmpty }) else {
            throw Failure.invalidRequest
        }
        exchangingRegistration = true
        defer { exchangingRegistration = false }
        if var order = heartbeatOrder {
            // Reserve before sending.  A timeout must never reuse a delivered sequence.
            guard order.sequence < Self.maxWireInteger else { throw Failure.invalidRequest }
            order.sequence += 1
            heartbeatOrder = order
        }
        let request = HeartbeatFields(
            leases: leases, admission: admission, sample: WorkerCapacitySample(value: sample), order: heartbeatOrder
        )
        let reply: Reply<HeartbeatReply> = try await call(.heartbeat, request)
        guard reply.body.pendingStops.allSatisfy({ !$0.isEmpty }), reply.accepted == nil else {
            throw Failure.invalidResponse
        }
        try requireCurrent(reply)
        return reply.body.pendingStops
    }

    public func assignment() async throws -> Lease {
        let reply: Reply<AssignmentReply> = try await call(.assignment, EmptyFields())
        if reply.accepted == false, reply.body.lease != nil { throw Failure.invalidResponse }
        try requireAcceptance(reply)
        guard let lease = reply.body.lease, lease.host == workerHostId, lease.controller == reply.fence,
              !lease.jobId.isEmpty, !lease.leaseId.isEmpty else { throw Failure.invalidResponse }
        return lease
    }

    public func payload(jobId: String, leaseId: String) async throws -> Payload {
        let request = try leaseFields(jobId: jobId, leaseId: leaseId)
        let reply: Reply<PayloadReply> = try await call(.payload, request)
        let body = reply.body
        if reply.accepted == false, body.command != nil || body.cwd != nil || body.timeoutMs != nil || body.reportOutput != nil {
            throw Failure.invalidResponse
        }
        try requireAcceptance(reply)
        guard let command = body.command, !command.isEmpty, command.utf16.count <= 16_000,
              let cwd = body.cwd, !cwd.isEmpty,
              let timeoutMs = body.timeoutMs, timeoutMs.isFinite, timeoutMs > 0 else { throw Failure.invalidResponse }
        return Payload(command: command, cwd: cwd, timeoutMs: timeoutMs, reportOutput: body.reportOutput == true)
    }

    public func report(_ report: Report) async throws -> Fence {
        _ = try leaseFields(jobId: report.jobId, leaseId: report.leaseId)
        guard report.endedAt.isFinite,
              report.output.map({ $0.text.utf8.count <= CommandOutput.maxUTF8Bytes }) ?? true,
              report.exitCode.map({ (-Self.maxWireInteger...Self.maxWireInteger).contains($0) }) ?? true else {
            throw Failure.invalidRequest
        }
        let reply: Reply<EmptyFields> = try await call(.report, report)
        // The controller can settle a persisted lease at its issuing fence
        // while returning a newer epoch for this same controller.
        try requireAcceptance(reply, allowNewerReportFence: true)
        return reply.fence
    }

    public func stopReceipt(jobId: String, leaseId: String) async throws -> Fence {
        let request = try leaseFields(jobId: jobId, leaseId: leaseId)
        let reply: Reply<StopReceiptReply> = try await call(.stopReceipt, request)
        let body = reply.body
        if body.jobId != nil || body.leaseId != nil {
            guard reply.accepted == true, body.jobId == jobId, body.leaseId == leaseId else {
                throw Failure.invalidResponse
            }
        }
        try requireAcceptance(reply)
        return reply.fence
    }

    private static let maxWireInteger = 9_007_199_254_740_991

    static func validWireHost(_ host: String) -> Bool {
        (host.hasPrefix("mac:") || host.hasPrefix("server:")) &&
            HostRecord.validHostId(host) && host == host.lowercased()
    }

    private func validate(_ sample: HostCapacitySample) throws {
        if let pressure = sample.memoryPressure, !["normal", "warning", "critical"].contains(pressure) {
            throw Failure.invalidRequest
        }
    }

    private func leaseFields(jobId: String, leaseId: String) throws -> LeaseFields {
        guard !jobId.isEmpty, !leaseId.isEmpty else { throw Failure.invalidRequest }
        return LeaseFields(jobId: jobId, leaseId: leaseId)
    }

    private func requireAcceptance(
        _ reply: Reply<some Decodable>, allowNewerReportFence: Bool = false
    ) throws {
        guard let accepted = reply.accepted else { throw Failure.invalidResponse }
        if !accepted {
            guard let reason = reply.reason, !reason.isEmpty else { throw Failure.invalidResponse }
            adopt(reply.fence)
            throw Failure.refused(status: 200)
        }
        if allowNewerReportFence, reply.fence.epoch > reply.sent.epoch, reply.fence.epoch >= controller.epoch {
            adopt(reply.fence)
            return
        }
        try requireCurrent(reply)
    }

    private func requireCurrent(_ reply: Reply<some Decodable>) throws {
        guard reply.fence == reply.sent, reply.fence == controller else { throw Failure.staleFence }
    }

    private func isAudienceFence(_ fence: Fence) -> Bool {
        fence.controllerId == audience && (0...Self.maxWireInteger).contains(fence.epoch)
    }

    private func adopt(_ fence: Fence) {
        if isAudienceFence(fence), fence.epoch > controller.epoch {
            heartbeatOrder = nil
            controller = fence
        }
    }

    private func call<Body: Decodable>(
        _ intent: Intent, _ fields: some Encodable
    ) async throws -> Reply<Body> {
        try Task.checkCancellation()
        let sent = controller
        let envelope = Envelope(
            hostId: workerHostId, audience: audience, controllerId: sent.controllerId, epoch: sent.epoch
        )
        var request = URLRequest(url: origin.url.appending(path: "api/placement/worker/" + intent.rawValue))
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("BotFleet-Worker bfw1.\(credentialId).\(secret.exposeSecret())", forHTTPHeaderField: "Authorization")
        do {
            request.httpBody = try JSONEncoder().encode(Request(envelope: envelope, fields: fields))
        } catch {
            throw Failure.invalidRequest
        }

        let data: Data
        let urlResponse: URLResponse
        do {
            (data, urlResponse) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw Failure.transport
        }
        try Task.checkCancellation()
        guard let response = urlResponse as? HTTPURLResponse,
              let responseURL = response.url, responseURL == request.url else { throw Failure.invalidResponse }

        if response.statusCode == 503 { throw Failure.inactive }
        guard response.statusCode == 200 else {
            if response.statusCode == 409,
               let conflict = try? JSONDecoder().decode(Conflict.self, from: data),
               !conflict.error.isEmpty, conflict.audience == nil || conflict.audience == audience {
                adopt(conflict.fence)
            }
            throw Failure.refused(status: response.statusCode)
        }

        guard let body = try? JSONDecoder().decode(WireReply<Body>.self, from: data),
              isAudienceFence(body.fence), body.audience == nil || body.audience == audience else {
            throw Failure.invalidResponse
        }
        return Reply(sent: sent, fence: body.fence, accepted: body.accepted, reason: body.reason, body: body.body)
    }
}

private extension PlacementWorkerClient {
    enum Intent: String {
        case register, heartbeat, assignment, payload, report
        case stopReceipt = "stop-receipt"
    }

    struct Envelope: Encodable {
        var authVersion = "1"
        var role = "execution-worker"
        var version = PlacementWireVersion.current
        var hostId: String
        var audience: String
        var controllerId: String
        var epoch: Int
    }

    struct Request<Fields: Encodable>: Encodable {
        var envelope: Envelope
        var fields: Fields

        func encode(to encoder: Encoder) throws {
            try envelope.encode(to: encoder)
            try fields.encode(to: encoder)
        }
    }

    struct EmptyFields: Codable {}

    struct RegisterFields: Encodable {
        var capabilities: [Capability]
        var sample: WorkerCapacitySample
    }

    struct RegisterReply: Decodable {
        let registrationId: String?

        private enum CodingKeys: String, CodingKey { case registrationId }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            // Only an absent receipt indicates a legacy, unordered controller.
            registrationId = fields.contains(.registrationId) ? try fields.decode(String.self, forKey: .registrationId) : nil
        }
    }

    struct HeartbeatOrder: Encodable {
        let registrationId: String
        var sequence: Int
    }

    struct HeartbeatFields: Encodable {
        var leases: [String]
        var admission: Admission
        var sample: WorkerCapacitySample
        var order: HeartbeatOrder?
    }

    struct LeaseFields: Encodable {
        var jobId: String
        var leaseId: String
    }

    struct Reply<Body> {
        var sent: Fence
        var fence: Fence
        var accepted: Bool?
        var reason: String?
        var body: Body
    }

    struct WireReply<Body: Decodable>: Decodable {
        var fence: Fence
        var accepted: Bool?
        var reason: String?
        var audience: String?
        var body: Body

        private enum CodingKeys: String, CodingKey {
            case accepted, reason, audience
        }

        init(from decoder: Decoder) throws {
            fence = try Fence(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            accepted = try fields.decodeIfPresent(Bool.self, forKey: .accepted)
            reason = try fields.decodeIfPresent(String.self, forKey: .reason)
            audience = try fields.decodeIfPresent(String.self, forKey: .audience)
            body = try Body(from: decoder)
        }
    }

    struct Conflict: Decodable {
        var error: String
        var fence: Fence
        var audience: String?

        private enum CodingKeys: String, CodingKey { case error, audience }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            error = try fields.decode(String.self, forKey: .error)
            audience = try fields.decodeIfPresent(String.self, forKey: .audience)
            fence = try Fence(from: decoder)
        }
    }

    struct HeartbeatReply: Decodable {
        var pendingStops: [String]
    }

    struct AssignmentReply: Decodable {
        var lease: Lease?
    }

    struct PayloadReply: Decodable {
        var command: String?
        var cwd: String?
        var timeoutMs: Double?
        var reportOutput: Bool?
    }

    struct StopReceiptReply: Decodable {
        var jobId: String?
        var leaseId: String?
    }
}

private final class WorkerSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        answer(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        answer(challenge, completionHandler: completionHandler)
    }

    private func answer(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
