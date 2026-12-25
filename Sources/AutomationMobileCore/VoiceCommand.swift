import Foundation

public enum VoiceCommand: Equatable, Sendable {
    case discardDictation, sendAndStop, stopAfterReply
    case reconnect, retryConfig, discardEnrollment, importBundle, onboarding, defaultRoute(AudioRoutePreference), pause, previous
    case help, stop, settings, close, audio, sync, health, push, readAlert, dismissAlert
    case faster, slower, speed(Int), length(Int), interrupt(Bool), screen(Bool)
    case mic(AudioPortKind?), output(AudioRoutePreference), agent(String), replay, setup

    private static let aliases = [
        "automation-mobile": ["automation", "this app", "это приложение", "автоматизацию", "автомейшн"],
        "chief": ["чифа", "шефа"],
        "therapy": ["терапия"],
        "bh": ["bh chief", "bubblehouse", "bubble house", "би эйч"]
    ]

    static func parse(_ text: String, bots: [BotProfile] = []) -> Self? {
        let phrase = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
            .replacingOccurrences(of: ", ", with: " ")
        if ["what can i say?", "что я могу сказать?"].contains(phrase) { return .help }
        if let command = byPhrase[phrase] { return command }
        for prefix in ["set speed to ", "скорость "] where phrase.hasPrefix(prefix) {
            let raw = phrase.dropFirst(prefix.count).replacingOccurrences(of: ",", with: ".")
            if let n = Double(raw), (0.5...2).contains(n), n * 10 == (n * 10).rounded() { return .speed(Int(n * 10)) }
        }
        for prefix in ["set reply length to ", "длина ответа "] where phrase.hasPrefix(prefix) {
            if let n = Int(phrase.dropFirst(prefix.count)), (40...200).contains(n), n % 10 == 0 { return .length(n) }
        }
        for prefix in ["switch to ", "switch me to ", "switch chat to ", "talk to ", "переключи на ", "переключись на ", "переключи меня на "] where phrase.hasPrefix(prefix) {
            let target = String(phrase.dropFirst(prefix.count))
            let matches = bots.filter { $0.name.lowercased() == target || $0.id == target || aliases[$0.id]?.contains(target) == true ||
                ($0.id == "therapy" && target == "терапию") || ($0.id == "chief" && target == "главного") }
            if matches.count == 1 { return .agent(matches[0].id) }
        }
        return nil
    }

    // Scribe can combine a dictation and the next command in one segment.
    // Only accept an entire new sentence, never an embedded phrase.
    static func controlSentence(_ segment: String) -> (sentence: String, kept: String)? {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        var tail = trimmed
        var kept = ""
        if let end = trimmed.dropLast().lastIndex(where: { ".!?".contains($0) }) {
            let next = trimmed.index(after: end)
            guard trimmed[next].isWhitespace else { return nil }
            kept = String(trimmed[...end])
            tail = String(trimmed[next...])
        }
        return (tail.trimmingCharacters(in: .whitespacesAndNewlines), kept)
    }

    static func draftControl(_ segment: String, bots: [BotProfile]) -> (command: VoiceCommand, kept: String)? {
        guard let (sentence, kept) = controlSentence(segment) else { return nil }
        let prefix = ["voice command ", "voice command, ", "голосовая команда ", "голосовая команда, "]
            .first { sentence.lowercased().hasPrefix($0) }
        guard let command = parse(String(sentence.dropFirst(prefix?.count ?? 0)), bots: bots) else { return nil }
        // Never erase earlier text from a sentence embedded in a longer segment.
        if command == .discardDictation, !kept.isEmpty, prefix == nil { return nil }
        switch command {
        case .agent, .help, .discardDictation: return (command, kept)
        default: return nil
        }
    }

    public struct Entry: Sendable {
        public let command: VoiceCommand
        public let effect: String
        public let phrases: [String]

        init(_ command: VoiceCommand, _ effect: String, _ phrases: [String]) {
            self.command = command
            self.effect = effect
            self.phrases = phrases
        }
    }

    public static let guide: [(title: String, entries: [Entry])] = [
        ("Listening · Прослушивание", [
            Entry(.discardDictation, "Clear unsent words and keep listening · Стереть черновик и слушать дальше",
                  ["discard dictation", "clear dictation", "discard draft", "discard the draft", "clear draft", "clear the draft", "cancel dictation", "отмени диктовку", "очисти черновик", "удали черновик", "сбрось диктовку"]),
            Entry(.sendAndStop, "Send the draft, mute the mic and read new messages aloud until Stop · Отправить черновик, выключить микрофон и читать новые сообщения вслух до нажатия Stop",
                  ["send and stop listening", "отправь и перестань слушать"]),
            Entry(.stopAfterReply, "Mute the mic without sending and read new messages aloud until Stop · Выключить микрофон без отправки и читать новые сообщения вслух до нажатия Stop",
                  ["stop after reply", "остановись после ответа"]),
            Entry(.pause, "Pause and keep the draft · Приостановить и сохранить черновик",
                  ["pause listening", "приостанови прослушивание"]),
            Entry(.stop, "End the voice session · Завершить голосовой сеанс",
                  ["stop listening", "please stop listening", "stop listening please", "end voice session", "хватит слушать", "перестань слушать", "прекрати слушать", "останови прослушивание", "закончи голосовой сеанс", "перестань слушать пожалуйста"]),
        ]),
        ("Playback · Воспроизведение", [
            Entry(.replay, "Replay the latest reply · Повторить последний ответ",
                  ["повтори", "повтори пожалуйста", "replay", "repeat last reply", "повтори последний ответ"]),
            Entry(.previous, "Play the previous reply · Озвучить предыдущий ответ",
                  ["previous", "previous reply", "предыдущий", "предыдущий ответ", "replay previous reply", "повтори предыдущий ответ"]),
            Entry(.faster, "Increase speed by 0.1× · Ускорить на 0,1×",
                  ["speak faster", "talk faster", "говори быстрее"]),
            Entry(.slower, "Decrease speed by 0.1× · Замедлить на 0,1×",
                  ["speak slower", "talk slower", "говори медленнее"]),
            Entry(.interrupt(true), "Let speech interrupt playback · Прерывать ответ голосом",
                  ["enable voice interruption", "включи прерывание голосом"]),
            Entry(.interrupt(false), "Ignore voice interruptions · Не прерывать ответ голосом",
                  ["disable voice interruption", "выключи прерывание голосом"]),
        ]),
        ("Settings · Настройки", [
            Entry(.help, "Show the voice command list · Показать список команд",
                  ["what can i say", "voice commands", "voice command", "show voice commands", "что я могу сказать", "голосовые команды", "покажи голосовые команды"]),
            Entry(.settings, "Show Settings · Открыть настройки",
                  ["open settings", "открой настройки"]),
            Entry(.close, "Close Settings · Закрыть настройки",
                  ["close settings", "закрой настройки"]),
            Entry(.audio, "Show audio controls · Открыть настройки звука",
                  ["open audio controls", "открой настройки звука"]),
            Entry(.screen(true), "Keep the screen awake on power · Не выключать экран на зарядке",
                  ["keep screen on while charging", "не гаси экран на зарядке"]),
            Entry(.screen(false), "Allow screen sleep on power · Разрешить выключение экрана на зарядке",
                  ["allow screen sleep while charging", "гаси экран на зарядке"]),
        ]),
        ("Microphone · Микрофон", [
            Entry(.mic(nil), "Choose automatically · Выбирать автоматически",
                  ["use automatic microphone", "выбирай микрофон автоматически"]),
            Entry(.mic(.usbAudio), "Select USB · Выбрать USB",
                  ["use usb microphone", "используй usb микрофон"]),
            Entry(.mic(.builtInMic), "Select the built-in mic · Выбрать встроенный микрофон",
                  ["use iphone microphone", "используй микрофон айфона"]),
            Entry(.mic(.bluetoothHFP), "Select a Bluetooth headset mic · Выбрать микрофон Bluetooth-гарнитуры",
                  ["use airpods microphone", "используй микрофон airpods"]),
        ]),
        ("Audio output · Вывод звука", [
            Entry(.output(.phone), "Switch to speakerphone · Включить громкую связь",
                  ["use speakerphone", "включи громкую связь"]),
            Entry(.output(.airpods), "Switch to AirPods · Переключиться на AirPods",
                  ["use airpods", "переключись на airpods"]),
            Entry(.output(.car), "Switch to car audio · Переключиться на аудиосистему машины",
                  ["use car audio", "включи звук в машине"]),
            Entry(.defaultRoute(.phone), "Prefer the phone by default · По умолчанию использовать телефон",
                  ["default to phone", "по умолчанию телефон"]),
            Entry(.defaultRoute(.airpods), "Prefer AirPods by default · По умолчанию использовать AirPods",
                  ["default to airpods", "по умолчанию airpods"]),
            Entry(.defaultRoute(.car), "Prefer car audio by default · По умолчанию использовать аудиосистему машины",
                  ["default to car audio", "по умолчанию машина"]),
        ]),
        ("Alerts & sync · Уведомления и синхронизация", [
            Entry(.readAlert, "Read the active urgent alert aloud · Озвучить срочное уведомление",
                  ["read urgent alert", "прочитай срочное уведомление"]),
            Entry(.dismissAlert, "Dismiss the active urgent alert · Скрыть срочное уведомление",
                  ["dismiss urgent alert", "скрой срочное уведомление"]),
            Entry(.push, "Refresh push registration if authorized · Обновить регистрацию, если уведомления разрешены",
                  ["refresh push registration", "обнови регистрацию уведомлений"]),
            Entry(.health, "Sync Apple Health if configured · Синхронизировать Apple Health, если настроено",
                  ["sync health now", "синхронизируй здоровье"]),
            Entry(.sync, "Fetch server settings · Загрузить настройки с сервера",
                  ["sync config", "синхронизируй настройки"]),
            Entry(.reconnect, "Reconnect to the server · Подключиться к серверу заново",
                  ["reconnect to server", "переподключись к серверу"]),
        ]),
        ("Setup · Подключение", [
            Entry(.setup, "Open server enrollment · Открыть регистрацию на сервере",
                  ["open enrollment", "открой регистрацию"]),
            Entry(.retryConfig, "Retry a pending setup download · Повторить загрузку настроек при регистрации",
                  ["retry config download", "повтори загрузку настроек"]),
            Entry(.discardEnrollment, "Confirm cancellation of pending enrollment · Подтвердить отмену незавершённой регистрации",
                  ["discard pending enrollment", "отмени регистрацию"]),
            Entry(.importBundle, "Confirm setup import from clipboard · Подтвердить импорт настроек из буфера",
                  ["import setup from clipboard", "импортируй настройки из буфера"]),
            Entry(.onboarding, "Confirm restarting setup · Подтвердить повторную настройку",
                  ["restart onboarding", "начни настройку заново"]),
        ]),
    ]

    private static let byPhrase = Dictionary(uniqueKeysWithValues: guide.flatMap { section in
        section.entries.flatMap { entry in entry.phrases.map { ($0, entry.command) } }
    })
}

extension VoiceCommand {
    public static func examples(bots: [BotProfile]) -> [Entry] {
        var entries = [
            Entry(.speed(12), "Speed 0.5–2× in steps of 0.1 · Скорость 0,5–2× с шагом 0,1",
                  ["set speed to 1.2", "скорость 1,2"]),
            Entry(.length(80), "Spoken reply target, 40–200 words in tens · Длина ответа от 40 до 200 слов с шагом 10",
                  ["set reply length to 80", "длина ответа 80"]),
        ]
        for bot in bots {
            let name = bot.id == "automation-mobile" ? "Automation" : bot.name
            var phrases = ["switch to \(name)", "talk to \(name)", "switch me to \(bot.id)",
                           "переключись на \(bot.name)", "переключи меня на \(bot.id)"]
            for alias in aliases[bot.id] ?? [] {
                phrases.append((alias.first?.isASCII == true ? "switch to " : "переключись на ") + alias)
            }
            if bot.id == "therapy" { phrases.append("переключись на терапию") }
            if bot.id == "chief" { phrases.append("переключись на главного") }
            phrases = phrases.filter { parse($0, bots: bots) == .agent(bot.id) }
            if !phrases.isEmpty {
                entries.append(Entry(.agent(bot.id), "Talk to · Собеседник — \(name)", phrases))
            }
        }
        return entries
    }
}
