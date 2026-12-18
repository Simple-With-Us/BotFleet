import Foundation

extension NativeMacModelBackup {
    func matches(_ input: TurnInput) -> Bool {
        botID.utf8.elementsEqual(input.botId.utf8)
            && threadID.utf8.elementsEqual(input.threadId.utf8)
            && input.modelId?.utf8.elementsEqual(primaryModel.utf8) == true
            && input.resumeSessionId == nil
    }

    /// The backup stays on the registered driver. A new provider thread
    /// must confirm the exact model before receiving the prompt.
    func freshAttempt(_ input: TurnInput) -> TurnInput {
        TurnInput(threadId: input.threadId, botId: input.botId, prompt: input.prompt,
                  modelId: model, workingDirectory: input.workingDirectory,
                  environment: input.environment, toolPreparation: input.toolPreparation)
            .requiringConfirmedModel()
    }
}

extension DatabaseService {
    /// Resolve the saved list again on this store. An active conversation
    /// can outlive an import, archive or model change.
    func requireCurrentBackup(_ choice: NativeMacModelBackup) throws {
        try requireWritableDesktopThread(botId: choice.botID, threadId: choice.threadID)
        guard let record = try loadBot(id: choice.botID),
              record.id.utf8.elementsEqual(choice.botID.utf8),
              record.threadId?.utf8.elementsEqual(choice.threadID.utf8) == true,
              // Older readers omit fields such as advisorModel. Do not lose
              // an unknown provider option by rebuilding a reduced selection.
              let object = try? JSONSerialization.jsonObject(with: Data(record.rawJSON.utf8)) as? [String: Any],
              let selection = object["modelSelection"] as? [String: Any],
              Set(selection.keys).isSubset(of: ["instanceId", "model", "fallbacks"]),
              let slots = selection["fallbacks"] as? [[String: Any]],
              slots.allSatisfy({ Set($0.keys).isSubset(of: ["instanceId", "model", "effort", "contextCap", "maxOutputTokens", "latest"]) }),
              let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
              NativeMacModelBackup.choices(for: bot, threadID: choice.threadID).contains(choice)
        else { throw NativeDesktopBotManagementError.invalidModelSelection }
    }
}
