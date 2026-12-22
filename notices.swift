import Foundation
import JavaScriptCore

// MARK: - Notification kinds

/// What the user can turn on and off and format. The raw value is the key in config.json.
enum Kind: String, CaseIterable, Identifiable {
    case files, claudeAttention, claudeDone

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: return "Файлы"
        case .claudeAttention: return "Claude просит внимания"
        case .claudeDone: return "Claude закончил"
        }
    }

    var hint: String {
        switch self {
        case .files: return "Копирование и перемещение файлов в Finder"
        case .claudeAttention: return "Claude Code ждёт ответа или разрешения"
        case .claudeDone: return "Claude Code закончил отвечать"
        }
    }

    /// Claude notifications change ~/.claude/settings.json, so they start turned off.
    var enabledByDefault: Bool { self == .files }

    /// Claude Code hook event behind this notification.
    var claudeEvent: String? {
        switch self {
        case .files: return nil
        case .claudeAttention: return "Notification"
        case .claudeDone: return "Stop"
        }
    }

    var defaultFormat: String {
        switch self {
        case .files:
            return "🗂️ Files\n\n{операция}\n{список}\n\nОткуда: {откуда}\nКуда: {куда}\nРазмер: {размер}"
        case .claudeAttention:
            return "🤖 Claude Code - {название}\n\n{ответ}\n\n🔔 Просит внимания!"
        case .claudeDone:
            return "🤖 Claude Code - {название}\n\n{ответ}"
        }
    }

    var placeholders: [String] {
        switch self {
        case .files: return ["операция", "список", "откуда", "куда", "размер"]
        case .claudeAttention: return ["название", "ответ", "проект", "причина"]
        case .claudeDone: return ["название", "ответ", "проект"]
        }
    }

    /// Example values for the preview and the test message.
    var sample: [String: String] {
        switch self {
        case .files:
            return fileValues("📦 Перемещено", [
                Item(name: "Фото", isDir: true, files: 21, size: 756_000_000, from: home + "/Downloads", to: "/Volumes/Backup"),
                Item(name: "update.bin", isDir: false, files: 1, size: 9_500_000, from: home + "/Downloads", to: "/Volumes/Backup"),
            ])
        case .claudeAttention, .claudeDone:
            return ["название": "Алгоритмы фильтрации новостей", "ответ": "Готово, проверь результат.",
                    "проект": "morning-news", "причина": "Claude needs your permission to use Bash"]
        }
    }
}

/// Stored per kind in config.json; a missing value means the default.
struct NoticeSettings: Codable { var enabled: Bool?; var format: String? }

extension Config {
    func isOn(_ k: Kind) -> Bool { notifications?[k.rawValue]?.enabled ?? k.enabledByDefault }
    func format(_ k: Kind) -> String { notifications?[k.rawValue]?.format ?? k.defaultFormat }

    mutating func update(_ k: Kind, _ change: (inout NoticeSettings) -> Void) {
        var all = notifications ?? [:]
        var n = all[k.rawValue] ?? NoticeSettings()
        change(&n)
        all[k.rawValue] = n
        notifications = all
    }
}

/// The current settings, shared by the settings window and the file monitor.
final class LiveConfig {
    private let lock = NSLock()
    private var value: Config
    init(_ c: Config) { value = c }
    var current: Config {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

// MARK: - Formatting

/// Replaces {placeholders}. A line whose placeholders are all empty is dropped.
func render(_ format: String, _ values: [String: String]) -> String {
    let re = try! NSRegularExpression(pattern: "\\{([^{}]+)\\}")
    var out: [String] = []
    for line in format.components(separatedBy: "\n") {
        let ns = line as NSString
        let found = re.matches(in: line, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            values[ns.substring(with: m.range(at: 1))].map { (range: m.range, value: $0) }
        }
        if !found.isEmpty && found.allSatisfy({ $0.value.isEmpty }) { continue }
        let s = NSMutableString(string: line)
        for f in found.reversed() { s.replaceCharacters(in: f.range, with: f.value) }
        out.append(s as String)
    }
    let text = out.joined(separator: "\n")
        .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return String(text.prefix(4000))
}

// MARK: - Claude Code hooks

enum Claude {
    static let settingsPath = home + "/.claude/settings.json"
    static let command = "\"$HOME/Applications/MacNotify.app/Contents/MacOS/MacNotify\" claude-hook"
    static let replyLimit = 300

    struct Failure: LocalizedError { let errorDescription: String? }

    /// Adds or removes only our own hooks. JavaScript keeps the order of keys in the file.
    private static let script = """
    function sync(text, command, want) {
        const s = text.trim() ? JSON.parse(text) : {};
        const before = JSON.stringify(s);
        const hooks = s.hooks || {};
        for (const event of Object.keys(want)) {
            const groups = hooks[event] || [];
            const has = groups.some(g => (g.hooks || []).some(h => h.command === command));
            if (want[event] && !has) {
                hooks[event] = groups.concat([{ matcher: "", hooks: [{ type: "command", command }] }]);
            } else if (!want[event] && has) {
                const left = groups
                    .map(g => ({ ...g, hooks: (g.hooks || []).filter(h => h.command !== command) }))
                    .filter(g => g.hooks.length);
                if (left.length) hooks[event] = left; else delete hooks[event];
            }
        }
        if (Object.keys(hooks).length) s.hooks = hooks; else delete s.hooks;
        return JSON.stringify(s) === before ? null : JSON.stringify(s, null, 2) + "\\n";
    }
    """

    /// Makes ~/.claude/settings.json match the switches.
    static func sync(_ c: Config) throws {
        var want: [String: Bool] = [:]
        for k in Kind.allCases { if let e = k.claudeEvent { want[e] = c.isOn(k) } }
        let path = (settingsPath as NSString).resolvingSymlinksInPath
        let exists = FileManager.default.fileExists(atPath: path)
        if !exists && !want.values.contains(true) { return }
        let text = exists ? try String(contentsOfFile: path, encoding: .utf8) : ""

        let js = JSContext()!
        js.evaluateScript(script)
        let r = js.objectForKeyedSubscript("sync")!.call(withArguments: [text, command, want])
        if let e = js.exception { throw Failure(errorDescription: "\(settingsPath): \(e)") }
        guard let r, r.isString, let new = r.toString() else { return }

        try FileManager.default.createDirectory(atPath: parent(path), withIntermediateDirectories: true)
        let mode = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int ?? 0o600
        try writeAtomically(Data(new.utf8), to: path, mode: mode)
    }

    /// Runs inside Claude Code: reads the event from stdin and sends the message.
    static func hook(dryRun: Bool) {
        let input = (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile())) as? [String: Any] ?? [:]
        guard let c = loadConfig(), let event = input["hook_event_name"] as? String,
              let kind = Kind.allCases.first(where: { $0.claudeEvent == event }), c.isOn(kind) else { return }
        let text = render(c.format(kind), values(input))
        if text.isEmpty { return }
        if dryRun { print(text); return }
        // Claude Code waits for the hook, so there are no long retries here.
        let r = Telegram(token: c.token).call("sendMessage", ["chat_id": c.chatId, "text": text,
                                                              "link_preview_options": ["is_disabled": true]], timeout: 10)
        if !r.ok { log("Telegram did not accept the Claude message: \(r.code)") }
    }

    static func values(_ input: [String: Any]) -> [String: String] {
        let project = (input["cwd"] as? String).map(base) ?? ""
        var (title, reply) = transcript(input["transcript_path"] as? String ?? "")
        if let last = input["last_assistant_message"] as? String, !last.isEmpty { reply = last }
        reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if reply.count > replyLimit { reply = reply.prefix(replyLimit) + "…" }
        if title.isEmpty { title = project.isEmpty ? "без названия" : project }
        return ["название": title, "ответ": reply, "проект": project, "причина": input["message"] as? String ?? ""]
    }

    /// Session title and Claude's last text reply. Transcripts can be large, so only the needed lines are parsed.
    static func transcript(_ path: String) -> (title: String, reply: String) {
        guard let data = FileManager.default.contents(atPath: path) else { return ("", "") }
        let titleTypes = [("custom-title", "customTitle"), ("agent-name", "agentName"), ("summary", "summary")]
        var titles: [String: Data] = [:], replies: [Data] = []
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let start = buf.baseAddress else { return }
            func has(_ p: UnsafeRawPointer, _ n: Int, _ s: String) -> Bool { memmem(p, n, s, s.utf8.count) != nil }
            var pos = 0
            while pos < buf.count {
                let p = start + pos
                let n = memchr(p, 10, buf.count - pos).map { UnsafeRawPointer($0) - p } ?? buf.count - pos
                if has(p, n, "\"type\":\"assistant\"") {
                    if has(p, n, "\"type\":\"text\"") { replies.append(Data(bytes: p, count: n)) }
                } else {
                    for (type, _) in titleTypes where has(p, n, "\"type\":\"\(type)\"") { titles[type] = Data(bytes: p, count: n) }
                }
                pos += n + 1
            }
        }
        func object(_ d: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
        var title = "", reply = ""
        for (type, key) in titleTypes {
            if let d = titles[type], let o = object(d), o["type"] as? String == type, let t = o[key] as? String, !t.isEmpty { title = t; break }
        }
        for d in replies.reversed() {
            guard let o = object(d), o["type"] as? String == "assistant", o["isSidechain"] as? Bool != true,
                  let parts = (o["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            reply = parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !reply.isEmpty { break }
        }
        return (title, reply)
    }
}
