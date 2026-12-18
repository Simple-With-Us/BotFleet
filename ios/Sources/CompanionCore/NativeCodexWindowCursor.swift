import CoreFoundation
import CryptoKit
import Foundation

/// Only adjacent, completed foreground sends may continue a provider thread.
/// The dispatcher consumes this reference before admitting another writer.
/// No credential, provider ID or account identifier is stored in the transcript.
struct NativeCodexWindowCursor: Sendable {
    struct Scope: Equatable, Sendable {
        let registration: UUID
        let driver: UUID
        let bot: Data
        let thread: Data
        let workspace: Data
        let model: Data?
        let environment: Data

        init?(_ input: TurnInput, driver: UUID) {
            let attachments = ChatAttachments.split(input.prompt)
            guard attachments.images.isEmpty, attachments.files.isEmpty,
                  let registration = input.macCodexRegistration, input.resumeSessionId == nil,
                  input.macBackup == nil, !input.requiresConfirmedModel, input.configOptions.isEmpty,
                  input.toolPreparation?.mounts.isEmpty != false, input.toolPreparation?.tools.isEmpty != false,
                  let directory = input.workingDirectory, directory.hasPrefix("/"),
                  Set(input.environment.keys).isSubset(of: ["HOME", "PATH", "TMPDIR"]),
                  let home = input.environment["HOME"], !home.isEmpty else { return nil }
            self.registration = registration
            self.driver = driver
            bot = Data(input.botId.utf8)
            thread = Data(input.threadId.utf8)
            workspace = Data(directory.utf8)
            model = input.modelId.map { Data($0.utf8) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard let bytes = try? encoder.encode(input.environment) else { return nil }
            environment = Data(SHA256.hash(data: bytes))
        }
    }

    struct Receipt: Sendable {
        let providerID: String
        let turnID: String
        let account: Data
    }

    let scope: Scope
    let receipt: Receipt
    let promptID: String
    let replyID: String
    let promptDigest: Data
    let replyDigest: Data

    init(scope: Scope, receipt: Receipt, promptID: String, prompt: String, replyID: String, reply: String) {
        self.scope = scope
        self.receipt = receipt
        self.promptID = promptID
        self.replyID = replyID
        promptDigest = Data(SHA256.hash(data: Data(prompt.utf8)))
        replyDigest = Data(SHA256.hash(data: Data(reply.utf8)))
    }

    func follows(_ history: [MessageRecord], before prompt: String) -> Bool {
        guard history.count == 3, let first = history.first, let last = history.last,
              first.id.utf8.elementsEqual(promptID.utf8), first.role == "user",
              promptDigest.elementsEqual(SHA256.hash(data: Data(first.content.utf8))),
              last.id.utf8.elementsEqual(prompt.utf8), last.role == "user",
              history.allSatisfy({ $0.threadId.utf8.elementsEqual(scope.thread) && $0.activeLeafId == nil && $0.kind == "text" })
        else { return false }
        let reply = history[1]
        return reply.role == "assistant" && reply.id.utf8.elementsEqual(replyID.utf8)
            && replyDigest.elementsEqual(SHA256.hash(data: Data(reply.content.utf8)))
    }
}

/// A single driver attempt.  Only the in-process Codex runner can supply
/// the account proof used to carry a successful local reply forward.
final class NativeCodexWindowAttempt: @unchecked Sendable {
    @TaskLocal static var current: NativeCodexWindowAttempt?
    let previous: NativeCodexWindowCursor.Receipt?
    private let lock = NSLock()
    private var invalidated = false
    private var verified: NativeCodexWindowCursor.Receipt?

    init(previous: NativeCodexWindowCursor.Receipt?) { self.previous = previous }

    func invalidate() {
        lock.withLock {
            invalidated = true
            verified = nil
        }
    }

    var receipt: NativeCodexWindowCursor.Receipt? { lock.withLock { verified } }
    var isValid: Bool { lock.withLock { !invalidated } }

    /// Shared workspaces and API keys have no unambiguous account identifier
    /// in this response.  Only personal logins with a stated email qualify.
    static func personalAccount(_ result: [String: Any]) -> Data? {
        guard let required = result["requiresOpenaiAuth"] as? NSNumber,
              CFGetTypeID(required) == CFBooleanGetTypeID(), required.boolValue,
              let account = result["account"] as? [String: Any],
              account["type"] as? String == "chatgpt",
              let plan = account["planType"] as? String, ["free", "go", "plus", "pro"].contains(plan),
              let email = account["email"] as? String, !email.isEmpty, email.utf8.count <= 512,
              !email.contains(where: { $0.isWhitespace }),
              JSONSerialization.isValidJSONObject(account),
              let encoded = try? JSONSerialization.data(withJSONObject: account, options: [.sortedKeys])
        else { return nil }
        return Data(SHA256.hash(data: encoded))
    }

    func confirm(account: Data?, providerID: String, turnID: String) {
        lock.withLock {
            guard !invalidated, verified == nil, let account,
                  previous == nil || (previous?.account == account &&
                    previous?.providerID.utf8.elementsEqual(providerID.utf8) == true &&
                    previous?.turnID.utf8.elementsEqual(turnID.utf8) == false),
                  !turnID.isEmpty, turnID.utf8.count <= 512,
                  !turnID.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
                  !providerID.isEmpty, providerID.utf8.count <= 256,
                  !providerID.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) })
            else { invalidated = true; verified = nil; return }
            verified = .init(providerID: providerID, turnID: turnID, account: account)
        }
    }
}
