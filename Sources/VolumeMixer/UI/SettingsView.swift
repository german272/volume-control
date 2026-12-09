import AppKit
import ServiceManagement
import SwiftUI

final class SettingsWindowController {
    private var window: NSWindow?
    private let model: MixerModel

    init(model: MixerModel) { self.model = model }

    func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.title = "Настройки VolumeMixer"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Polls permission states that have no change notifications.
private final class PermissionState: ObservableObject {
    @Published var accessibility = false
    @Published var inputMonitoring = false
    @Published var capture = AudioCapturePermission.Status.unknown
    @Published var launchAtLogin = false
    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
    }

    deinit { timer?.invalidate() }

    func refresh() {
        accessibility = AXIsProcessTrusted()
        inputMonitoring = HotKeyManager.inputMonitoringGranted
        capture = AudioCapturePermission.status
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

struct SettingsView: View {
    @ObservedObject var model: MixerModel
    @StateObject private var permissions = PermissionState()
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var discordStatus = ""
    @State private var loginError: String?
    @State private var externalMute = HotKeyManager.shared.externalMuteOpensMixer

    var body: some View {
        Form {
            Section("Общие") {
                Toggle("Запускать при входе в систему", isOn: Binding(
                    get: { permissions.launchAtLogin },
                    set: { setLaunchAtLogin($0) }
                ))
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }

                LabeledContent("Горячая клавиша") {
                    Text("⌘F10").font(.system(.body, design: .rounded).weight(.medium))
                }
                PermissionRow(
                    title: "Универсальный доступ",
                    detail: "Нужен, чтобы ⌘F10 работал без fn: на клавиатуре Mac F10 — это клавиша Mute.",
                    granted: permissions.accessibility,
                    action: {
                        HotKeyManager.shared.startMediaKeyTap(prompt: true)
                        HotKeyManager.openAccessibilitySettings()
                    }
                )
                Toggle(isOn: Binding(
                    get: { externalMute },
                    set: { externalMute = $0; HotKeyManager.shared.externalMuteOpensMixer = $0; permissions.refresh() }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Кнопка Mute на внешней клавиатуре открывает микшер")
                        Text("Например, нажатие на крутилку громкости Keychron. F10 на клавиатуре MacBook по-прежнему выключает звук.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if externalMute {
                    PermissionRow(
                        title: "Мониторинг ввода",
                        detail: "Нужен, чтобы понять, с какой клавиатуры пришло нажатие Mute.",
                        granted: permissions.inputMonitoring,
                        action: {
                            if !HotKeyManager.shared.startExternalButtonMonitor(prompt: true) {
                                HotKeyManager.openInputMonitoringSettings()
                            }
                            permissions.refresh()
                        }
                    )
                }
                PermissionRow(
                    title: "Запись системного звука",
                    detail: "Нужна для громкости отдельных приложений (кроме Spotify и Discord в режиме интеграции).",
                    granted: permissions.capture == .authorized,
                    action: {
                        if permissions.capture == .unknown {
                            AudioCapturePermission.request { _ in permissions.refresh(); model.recheckCapturePermission() }
                        } else {
                            AudioCapturePermission.openSystemSettings()
                        }
                    }
                )
            }

            Section("Spotify") {
                Toggle("Менять громкость внутри Spotify", isOn: $model.spotifyEnabled)
                Text("Слайдер в микшере и громкость в самом Spotify — одно и то же значение. Работает через AppleScript, при первом использовании macOS спросит разрешение.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.spotifyNeedsPermission {
                    HStack {
                        Text("Нет разрешения на управление Spotify").font(.caption).foregroundStyle(.red)
                        Spacer()
                        Button("Открыть настройки") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
                        }.controlSize(.small)
                    }
                }
            }

            Section("Discord") {
                Toggle("Менять громкость внутри Discord", isOn: $model.discordEnabled)
                if model.discordEnabled {
                    TextField("Client ID", text: $clientID)
                    SecureField("Client Secret", text: $clientSecret)
                    HStack {
                        Button("Сохранить и подключить") {
                            model.discord.clientID = clientID
                            model.discord.clientSecret = clientSecret
                            model.discord.reconnect()
                        }
                        Button("Сбросить авторизацию") { model.discord.forgetAuthorization() }
                        Spacer()
                    }
                    LabeledContent("Статус") { Text(discordStatus).foregroundStyle(.secondary) }
                }
                DisclosureGroup("Как подключить Discord") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Discord пускает к управлению звуком только зарегистрированные приложения, поэтому один раз нужно создать своё:")
                        Text("1. Открой discord.com/developers/applications → New Application (любое имя).")
                        Text("2. Вкладка OAuth2: скопируй Client ID и Client Secret (Reset Secret).")
                        Text("3. Там же в Redirects добавь http://localhost и сохрани.")
                        Text("4. Вставь ID и Secret сюда и нажми «Сохранить и подключить».")
                        Text("5. В Discord появится окно авторизации — нажми «Авторизовать».")
                        Link("Открыть Discord Developer Portal", destination: URL(string: "https://discord.com/developers/applications")!)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                }
                Text("Без подключения Discord регулируется как обычное приложение.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            clientID = model.discord.clientID
            clientSecret = model.discord.clientSecret
            discordStatus = model.discord.status.text
            permissions.refresh()
        }
        .onReceive(model.objectWillChange) { _ in
            DispatchQueue.main.async { discordStatus = model.discord.status.text }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            discordStatus = model.discord.status.text
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        permissions.refresh()
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if granted {
                Label("Есть", systemImage: "checkmark.circle.fill").foregroundStyle(.green).labelStyle(.titleAndIcon)
            } else {
                Button("Разрешить", action: action)
            }
        }
    }
}
