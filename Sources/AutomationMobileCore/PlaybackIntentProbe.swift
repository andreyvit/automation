import Foundation

/// A provisional transcript is isolated from the conversation. The original PCM
/// stays buffered for the main recognizer if the listener actually takes the floor.
enum PlaybackIntentProbe {
    static func decide(pcm: [Data], audio: any VoiceAudioIO, factory: any ScribeSessionFactory,
                       classifier: any PlaybackIntentClassifier, played: String?) async -> PlaybackIntent {
        let start = ContinuousClock.now
        let session = factory.makeSession()
        let decision = await withTaskGroup(of: PlaybackIntent.self) { group in
            group.addTask {
                let events = await session.makeEventStream()
                do {
                    try await session.start()
                    var heard = DraftBuffer()
                    var consumed = 0
                    for await event in events {
                        guard !Task.isCancelled else { return .uncertain }
                        switch event {
                        case .connected:
                            // Include the rest of a short phrase while the socket opens.
                            try await Task.sleep(for: .milliseconds(240))
                            let tail = await audio.pendingInterruptionAudio()
                            consumed = tail.count
                            await session.sendAudio((pcm + tail).reduce(into: Data()) { $0.append($1) })
                            await session.commit()
                        case .partial(let text): VoiceDiagnostics.record("probe.partial", text)
                        case .committed(let transcript):
                            VoiceDiagnostics.record("probe.final", transcript)
                            heard.applyCommitted(transcript)
                            let text = heard.fullText
                            if !text.isEmpty {
                                let result = await classifier.playbackIntent(transcript: text, played: played)
                                if isQuoted(text) { return .keepSpeaking }
                                let decision = resolve(result, words: normalize(text), played: played)
                                if decision != .uncertain { return decision }
                            }
                            // The handoff buffer is append-only within the probe deadline (5s capacity).
                            // Only feed new samples. The main recognizer still gets the entire buffer.
                            try await Task.sleep(for: .milliseconds(320))
                            let tail = await audio.pendingInterruptionAudio()
                            guard tail.count > consumed else { return .uncertain }
                            await session.sendAudio(tail.dropFirst(consumed).reduce(into: Data()) { $0.append($1) })
                            consumed = tail.count
                            await session.commit()
                        case .disconnected: return .uncertain
                        default: break
                        }
                    }
                } catch {
                    if !Task.isCancelled { VoiceDiagnostics.record("probe.error", String((error as NSError).code)) }
                }
                return .uncertain
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(3500))
                return .uncertain
            }
            let first = await group.next() ?? .uncertain
            group.cancelAll()
            await session.stop()
            return first
        }
        VoiceDiagnostics.record("probe.decision", "\(decision) \(start.duration(to: .now))")
        return decision
    }

    static func normalize(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func isQuoted(_ text: String) -> Bool {
        text.contains { "“”«»\"".contains($0) }
    }

    static func asksToRepeat(_ words: String) -> Bool {
        ["repeat", "repeat please", "please repeat", "repeat that", "say that again",
         "repeat the last message", "repeat your last message", "повтори", "повтори пожалуйста"].contains(words)
    }

    static func resolve(_ result: PlaybackIntent, words: String, played: String?) -> PlaybackIntent {
        guard !words.isEmpty else { return .keepSpeaking }
        if ["uh huh", "uhuh", "mm hmm", "mhm", "got it", "i got it", "ага", "угу"].contains(words) {
            return .keepSpeaking
        }
        if let played, (" " + normalize(played) + " ").contains(" " + words + " ") { return .keepSpeaking }
        if VoiceCommand.parse(words) == .previous { return .previousReply }
        if VoiceCommand.parse(words) == .replay { return .repeatReply }
        if result == .uncertain && asksToRepeat(words) { return .repeatReply }
        if result == .uncertain && ["stop", "stop talking", "stop listening", "стоп"].contains(words) {
            return .interrupt
        }
        return result
    }
}
