import AppKit
import SwiftUI

// MARK: - Model

final class SettingsModel: ObservableObject {
    @Published private(set) var config: Config
    @Published var diskAccess = true
    // Window state lives here: @State needs a macro plugin that Command Line Tools do not have.
    @Published var kind = Kind.files { didSet { status = "" } }
    @Published var status = ""
    @Published var sending = false
    let live: LiveConfig

    init(_ live: LiveConfig) { self.live = live; config = live.current }

    func setEnabled(_ k: Kind, _ on: Bool) { save(k) { $0.enabled = on } }
    func setFormat(_ k: Kind, _ text: String) { save(k) { $0.format = text == k.defaultFormat ? nil : text } }

    private func save(_ k: Kind, _ change: (inout NoticeSettings) -> Void) {
        // Start from the file, so that keys edited there by hand are kept.
        var c = loadConfig() ?? config
        c.update(k, change)
        do {
            if k.claudeEvent != nil { try Claude.sync(c) }
            try saveConfig(c)
            config = c
            live.current = c
        } catch {
            objectWillChange.send()   // puts the switch back
            let a = NSAlert()
            a.messageText = "Не удалось сохранить настройки"
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    private var kind: Kind { model.kind }

    private var format: Binding<String> {
        Binding(get: { model.config.format(kind) }, set: { model.setFormat(kind, $0) })
    }
    private var enabled: Binding<Bool> {
        Binding(get: { model.config.isOn(kind) }, set: { model.setEnabled(kind, $0) })
    }
    private var preview: String { render(model.config.format(kind), kind.sample) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $model.kind) { ForEach(Kind.allCases) { Text($0.title).tag($0) } }
                .pickerStyle(.segmented).labelsHidden()

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Присылать уведомления").font(.headline)
                    Text(kind.hint).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Присылать уведомления", isOn: enabled).toggleStyle(.switch).labelsHidden()
            }
            if kind == .files && !model.diskAccess {
                HStack {
                    Label("Нет полного доступа к диску, файлы не отслеживаются", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Открыть настройки", action: openDiskAccess)
                }
            }
            Divider()

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Формат").font(.headline)
                    TextEditor(text: format)
                        .font(.system(size: 13)).scrollContentBackground(.hidden).padding(6)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Как это выглядит").font(.headline)
                    ScrollView {
                        Text(preview.isEmpty ? "Пустое сообщение не отправляется" : preview)
                            .foregroundStyle(preview.isEmpty ? .secondary : .primary)
                            .font(.system(size: 13)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    }
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .frame(minHeight: 210)

            HStack(spacing: 6) {
                Text("Вставить:").foregroundStyle(.secondary)
                ForEach(kind.placeholders, id: \.self) { p in
                    Button("{\(p)}") { insert("{\(p)}") }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            Text("Если для строки нет данных, она пропускается. Изменения сохраняются сразу.")
                .font(.callout).foregroundStyle(.secondary)

            HStack {
                Button("Вернуть стандартный") { model.setFormat(kind, kind.defaultFormat) }
                    .disabled(model.config.format(kind) == kind.defaultFormat)
                Spacer()
                Text(model.status).foregroundStyle(.secondary)
                Button("Отправить пример", action: sendSample).disabled(model.sending || preview.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 440)
    }

    /// Inserts at the cursor when the editor is focused, otherwise at the end.
    private func insert(_ s: String) {
        if let t = NSApp.keyWindow?.firstResponder as? NSTextView, t.isEditable {
            t.insertText(s, replacementRange: t.selectedRange())
        } else { model.setFormat(kind, model.config.format(kind) + s) }
    }

    private func sendSample() {
        let c = model.config, text = preview
        model.sending = true; model.status = "Отправляю…"
        DispatchQueue.global().async {
            let r = Telegram(token: c.token).call("sendMessage", ["chat_id": c.chatId, "text": text,
                                                                  "link_preview_options": ["is_disabled": true]], timeout: 15)
            DispatchQueue.main.async {
                model.sending = false
                model.status = r.ok ? "Отправлено" : "Не отправилось: \(r.json["description"] as? String ?? "нет связи")"
            }
        }
    }
}

func openDiskAccess() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
}

// MARK: - Menu bar

final class TrayApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model: SettingsModel
    var item: NSStatusItem!
    var window: NSWindow?

    init(_ m: SettingsModel) { model = m }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        updateIcon()
        // Without an Edit menu, copy and paste shortcuts do not work in the format editor.
        let edit = NSMenu(title: "Правка")
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let main = NSMenu(), holder = NSMenuItem()
        holder.submenu = edit
        main.addItem(NSMenuItem())   // the first item is always the app's own menu
        main.addItem(holder)
        NSApp.mainMenu = main
    }

    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { openSettings(); return false }

    func updateIcon() {
        let on = Kind.allCases.contains { model.config.isOn($0) }
        let name = !model.diskAccess ? "bell.badge" : on ? "bell" : "bell.slash"
        item?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "MacNotify")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = self
            menu.addItem(i)
            return i
        }
        if !model.diskAccess {
            _ = add("⚠️ Дать доступ к диску…", #selector(diskAccess))
            menu.addItem(.separator())
        }
        for k in Kind.allCases {
            let i = add(k.title, #selector(toggle(_:)))
            i.state = model.config.isOn(k) ? .on : .off
            i.representedObject = k.rawValue
        }
        menu.addItem(.separator())
        _ = add("Настройки…", #selector(openSettings), ",")
        _ = add("Выйти", #selector(quit), "q")
    }

    func menuDidClose(_ menu: NSMenu) { DispatchQueue.main.async { self.updateIcon() } }

    @objc func toggle(_ i: NSMenuItem) {
        guard let k = (i.representedObject as? String).flatMap(Kind.init) else { return }
        model.setEnabled(k, !model.config.isOn(k))
        updateIcon()
    }

    @objc func diskAccess() { openDiskAccess() }

    @objc func openSettings() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            w.title = "MacNotify"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in self?.updateIcon() }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// launchd restarts the app when it just exits, so the job is stopped instead. It is back after the next login.
    @objc func quit() {
        launchctl("bootout", "gui/\(getuid())/local.mac-notify")
        NSApp.terminate(nil)
    }
}

// MARK: - Start

func launchctl(_ args: String...) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    p.standardError = FileHandle.nullDevice
    if (try? p.run()) != nil { p.waitUntilExit() }
}

/// Does nothing when the job is already running.
func startLaunchdJob() {
    launchctl("bootstrap", "gui/\(getuid())", home + "/Library/LaunchAgents/local.mac-notify.plist")
    launchctl("kickstart", "gui/\(getuid())/local.mac-notify")
}

func hasDiskAccess() -> Bool {
    guard let d = opendir(home + "/.Trash") else { return false }
    closedir(d)
    return true
}

/// Access granted later reaches only a new process, so it is checked in one; then launchd restarts the app.
func restartWhenDiskAccessIsGranted() {
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
        let p = Process()
        p.executableURL = Bundle.main.executableURL
        p.arguments = ["check-access"]
        if (try? p.run()) != nil {
            p.waitUntilExit()
            if p.terminationStatus == 0 { exit(0) }
        }
        restartWhenDiskAccessIsGranted()
    }
}

func runApp(_ live: LiveConfig, diskAccess: Bool) -> Never {
    let model = SettingsModel(live)
    model.diskAccess = diskAccess
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = TrayApp(model)
    app.delegate = delegate
    // App Nap would delay the timers of an app without windows.
    let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "watching files")
    withExtendedLifetime((delegate, activity)) { app.run() }
    exit(0)
}
