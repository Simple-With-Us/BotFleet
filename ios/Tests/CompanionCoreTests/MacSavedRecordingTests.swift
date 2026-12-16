import Foundation
import Testing
@testable import CompanionCore

struct MacSavedRecordingTests {
    private let name = "7e62ef5f-3b5f-4dcf-9cad-e870b6c6d633.wav"

    private func target(
        host: MacComposerHost = .nativeThisMac,
        thread: String = "conversation",
        destination: MacComposerDestination = .bot("bot"),
        generation: UUID = UUID()
    ) -> MacComposerTarget {
        MacComposerTarget(generation: generation, address: .init(host: host, destination: destination, threadId: thread))
    }

    private func message(id: String = "saved", path: String? = nil) -> Message {
        var message = Message(id: id, role: .user, kind: .text, at: 1)
        message.recording = IncomingRecording(path: path ?? "/api/attachments/\(name)", transcript: "Original words")
        return message
    }

    @Test func recordingMustBelongToAnExactSavedRowAndConnection() throws {
        let row = message()
        let target = target()
        let reference = try #require(MacSavedRecording(message: row, target: target))
        #expect(reference.matches(target: target, message: row))
        #expect(!reference.matches(target: self.target(), message: row))
        #expect(!reference.matches(target: self.target(thread: "other", generation: target.generation), message: row))
        #expect(!reference.matches(target: self.target(destination: .room("bot"), generation: target.generation), message: row))
        let paired = self.target(host: .thisMac(origin: try HostOrigin("http://127.0.0.1:8809").url),
                                 generation: target.generation)
        #expect(!reference.matches(target: paired, message: row))
        #expect(!reference.matches(target: target, message: message(id: "different")))
        #expect(!reference.matches(target: target, message: nil))
        var changed = row
        changed.recording?.path = "/api/attachments/28629839-517e-4e16-a1c3-fb99b004e73b.wav"
        #expect(!reference.matches(target: target, message: changed))
        var pending = row
        pending.queued = true
        #expect(MacSavedRecording(message: pending, target: target) == nil)
        var synthesized = row
        synthesized.role = .bot
        #expect(MacSavedRecording(message: synthesized, target: target) == nil)
        var unrecognized = row
        unrecognized.recording?.engine = "unrecognized"
        #expect(MacSavedRecording(message: unrecognized, target: target) == nil)
        #expect(MacSavedRecording(message: message(id: "other/saved"), target: target) == nil)
    }

    @Test func localReadUsesOnlyTheImportedAttachmentDirectory() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let legacy = base.appendingPathComponent("attachments", isDirectory: true)
        let native = base.appendingPathComponent("native/attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: native, withIntermediateDirectories: true)
        let store = NativeMacChatAttachmentStore(directory: native, legacyRecordingsDirectory: legacy)
        let target = target()
        let row = message()
        let payload = try JSONEncoder().encode(row)
        let stored = MessageRecord(id: row.id, threadId: target.threadId, role: "user", content: "Original words",
                                   metadataJSON: String(decoding: payload, as: UTF8.self))
        let projected = try #require(NativeDesktopFleetSource.message(from: stored))
        let reference = try #require(MacSavedRecording(message: projected, target: target))
        let file = legacy.appendingPathComponent(name)
        let unrelated = native.appendingPathComponent(name)
        try RecordingPlaybackStub.wav.write(to: unrelated)
        #expect(try await store.recordingData(for: reference) == nil)
        try RecordingPlaybackStub.wav.write(to: file)
        #expect(try await store.recordingData(for: reference) == RecordingPlaybackStub.wav)
        for path in [unrelated.path, "https://example.invalid/api/attachments/\(name)", "/api/attachments/../\(name)",
                     "/api/attachments/%2f\(name)", "/api/attachments/\(name)?other"] {
            #expect(MacSavedRecording(message: message(path: path), target: target) == nil)
        }

        try Data(repeating: 0, count: 48).write(to: file)
        #expect(try await store.recordingData(for: reference) == nil)
        let large = try FileHandle(forWritingTo: file)
        try large.truncate(atOffset: UInt64(ChatAttachments.fileMaxBytes) + 1)
        try large.close()
        await #expect(throws: MacAttachmentFileError.self) { _ = try await store.recordingData(for: reference) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.linkItem(at: unrelated, to: file)
        #expect(try await store.recordingData(for: reference) == nil)
        #expect(try await MacSelectedAttachment.load(unrelated).data == RecordingPlaybackStub.wav)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: unrelated)
        #expect(try await store.recordingData(for: reference) == nil)
        try FileManager.default.removeItem(at: legacy)
        try FileManager.default.createSymbolicLink(at: legacy, withDestinationURL: native)
        #expect(try await store.recordingData(for: reference) == nil)
    }

    @Test func pairedPlaybackUsesOnlyTheExactMessageEndpoint() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordingPlaybackStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = CompanionClient(connection: Connection(name: "Fixture", host: "127.0.0.1", port: 8809),
                                     token: "fixture-pairing", session: session)
        let host = MacComposerHost.thisMac(origin: try HostOrigin("http://127.0.0.1:8809").url)
        let target = target(host: host)
        let reference = try #require(MacSavedRecording(message: message(), target: target))
        #expect(try await client.recording(for: reference) == RecordingPlaybackStub.wav)

        for id in ["missing", "html", "oversize", "truncated"] {
            let reference = try #require(MacSavedRecording(message: message(id: id), target: target))
            await #expect(throws: APIError.self) { _ = try await client.recording(for: reference) }
        }

        let differentHost = MacComposerHost.thisMac(origin: try HostOrigin("http://127.0.0.1:8810").url)
        let different = try #require(MacSavedRecording(message: message(), target: self.target(host: differentHost)))
        await #expect(throws: SavedHostError.self) { _ = try await client.recording(for: different) }
    }
}

private final class RecordingPlaybackStub: URLProtocol {
    // A one-channel, 8 kHz, 16-bit PCM WAV with two silent samples.
    static let wav = Data([
        0x52, 0x49, 0x46, 0x46, 40, 0, 0, 0, 0x57, 0x41, 0x56, 0x45,
        0x66, 0x6d, 0x74, 0x20, 16, 0, 0, 0, 1, 0, 1, 0,
        0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0,
        0x64, 0x61, 0x74, 0x61, 4, 0, 0, 0, 0, 0, 0, 0,
    ])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1", url.port == 8809, request.httpMethod == "GET",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-pairing" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var status = 200
        var mime = "audio/wav"
        var body = Self.wav
        var length = body.count
        switch url.path {
        case "/api/threads/conversation/messages/saved/recording": break
        case "/api/threads/conversation/messages/missing/recording": status = 404
        case "/api/threads/conversation/messages/html/recording": mime = "text/html"
        case "/api/threads/conversation/messages/oversize/recording": length = ChatAttachments.fileMaxBytes + 1
        case "/api/threads/conversation/messages/truncated/recording":
            body.removeLast()
            length = body.count
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": mime, "Content-Length": String(length)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
