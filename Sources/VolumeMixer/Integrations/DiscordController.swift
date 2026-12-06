import AppKit
import Foundation

/// Controls Discord's own voice settings (output volume, mute, deafen) through its local RPC API.
///
/// Discord only lets registered applications use RPC: the user creates an app at
/// discord.com/developers, enters its Client ID and Secret once, and approves access in Discord.
/// Tokens are kept in the Keychain and refreshed automatically.
final class DiscordController {
    static let bundleID = "com.hnc.Discord"
    static let redirectURI = "http://localhost"
    private static let scopes = ["rpc", "rpc.voice.read", "rpc.voice.write"]

    enum Status: Equatable {
        case disabled
        case notConfigured
        case discordNotRunning
        case connecting
        case waitingForApproval
        case ready
        case failed(String)

        var text: String {
            switch self {
            case .disabled: "Выключено"
            case .notConfigured: "Укажи Client ID и Client Secret"
            case .discordNotRunning: "Discord не запущен"
            case .connecting: "Подключение…"
            case .waitingForApproval: "Подтверди доступ в окне Discord"
            case .ready: "Подключено"
            case .failed(let message): "Ошибка: \(message)"
            }
        }
    }

    /// Called on the main queue whenever status or voice settings change.
    var onChange: (() -> Void)?

    private(set) var status: Status = .disabled { didSet { if status != oldValue { onChange?() } } }
    private(set) var outputVolume: Double = 100 // Discord scale: 0...200
    private(set) var micMuted = false
    private(set) var deafened = false

    private let ipc = DiscordIPC()
    private var enabled = false
    private var retryTimer: Timer?
    private var triedRefresh = false
    private var authRejected = false
    private var pendingVolume: Double?
    private var volumeFlush: DispatchWorkItem?
    private var launchObserver: NSObjectProtocol?

    var clientID: String {
        get { UserDefaults.standard.string(forKey: "discord.clientID") ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "discord.clientID") }
    }

    var clientSecret: String {
        get { Keychain.get("discord.clientSecret") ?? "" }
        set { Keychain.set("discord.clientSecret", newValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var isConfigured: Bool { !clientID.isEmpty && !clientSecret.isEmpty }

    var isDiscordRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
    }

    init() {
        ipc.onMessage = { [weak self] op, json in self?.handle(op, json) }
        ipc.onClose = { [weak self] reason in
            guard let self, self.enabled else { return }
            if case .failed = self.status {} else {
                self.status = self.isDiscordRunning ? .failed(reason) : .discordNotRunning
            }
        }
    }

    // MARK: Lifecycle

    func start() {
        enabled = true
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier == Self.bundleID {
                // Give Discord a moment to open its RPC socket.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.connectIfNeeded() }
            }
        }
        retryTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.connectIfNeeded()
        }
        connectIfNeeded()
    }

    func stop() {
        enabled = false
        retryTimer?.invalidate()
        retryTimer = nil
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        launchObserver = nil
        ipc.disconnect()
        status = .disabled
    }

    /// Reconnect from scratch, e.g. after the user changed credentials.
    func reconnect() {
        guard enabled else { return }
        ipc.disconnect()
        status = .connecting
        connectIfNeeded(force: true)
    }

    func forgetAuthorization() {
        Keychain.set("discord.accessToken", nil)
        Keychain.set("discord.refreshToken", nil)
        reconnect()
    }

    private func connectIfNeeded(force: Bool = false) {
        guard enabled else { return }
        guard isConfigured else { status = .notConfigured; return }
        guard isDiscordRunning else { ipc.disconnect(); status = .discordNotRunning; return }
        if ipc.isConnected && !force { return }
        // After the user declined access in Discord, don't keep popping the prompt up.
        if authRejected && !force { return }
        authRejected = false
        status = .connecting
        triedRefresh = false
        guard ipc.connect() else {
            status = .failed("RPC-сокет Discord не найден")
            return
        }
        ipc.send(.handshake, ["v": 1, "client_id": clientID])
    }

    // MARK: Voice settings

    func setOutputVolume(_ value: Double) {
        outputVolume = max(0, min(200, value))
        pendingVolume = outputVolume
        guard volumeFlush == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.volumeFlush = nil
            if let v = self.pendingVolume {
                self.pendingVolume = nil
                self.command("SET_VOICE_SETTINGS", args: ["output": ["volume": v]])
            }
        }
        volumeFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func setDeafened(_ value: Bool) {
        deafened = value
        command("SET_VOICE_SETTINGS", args: ["deaf": value])
        onChange?()
    }

    func setMicMuted(_ value: Bool) {
        micMuted = value
        command("SET_VOICE_SETTINGS", args: ["mute": value])
        onChange?()
    }

    // MARK: Protocol

    private func command(_ cmd: String, args: [String: Any] = [:], evt: String? = nil) {
        var payload: [String: Any] = ["cmd": cmd, "args": args, "nonce": UUID().uuidString]
        if let evt { payload["evt"] = evt }
        ipc.send(.frame, payload)
    }

    private func handle(_ op: DiscordIPC.Opcode, _ json: [String: Any]) {
        let cmd = json["cmd"] as? String ?? ""
        let evt = json["evt"] as? String
        let data = json["data"] as? [String: Any] ?? [:]

        if evt == "ERROR" {
            handleError(cmd: cmd, message: data["message"] as? String ?? "неизвестная ошибка")
            return
        }

        switch (cmd, evt) {
        case ("DISPATCH", "READY"):
            if let token = Keychain.get("discord.accessToken") {
                command("AUTHENTICATE", args: ["access_token": token])
            } else {
                authorize()
            }
        case ("AUTHORIZE", _):
            guard let code = data["code"] as? String else { return }
            status = .connecting
            exchange(["grant_type": "authorization_code", "code": code, "redirect_uri": Self.redirectURI])
        case ("AUTHENTICATE", _):
            status = .ready
            command("SUBSCRIBE", evt: "VOICE_SETTINGS_UPDATE")
            command("GET_VOICE_SETTINGS")
        case ("GET_VOICE_SETTINGS", _), ("DISPATCH", "VOICE_SETTINGS_UPDATE"), ("SET_VOICE_SETTINGS", _):
            apply(voiceSettings: data)
        default:
            break
        }
    }

    private func handleError(cmd: String, message: String) {
        switch cmd {
        case "AUTHENTICATE":
            // Token expired or revoked: refresh once, otherwise ask the user again.
            if !triedRefresh, let refresh = Keychain.get("discord.refreshToken") {
                triedRefresh = true
                exchange(["grant_type": "refresh_token", "refresh_token": refresh])
            } else {
                Keychain.set("discord.accessToken", nil)
                authorize()
            }
        case "AUTHORIZE":
            authRejected = true
            status = .failed(message)
        case "SET_VOICE_SETTINGS", "GET_VOICE_SETTINGS", "SUBSCRIBE":
            NSLog("Discord \(cmd) error: \(message)")
        default:
            status = .failed(message)
        }
    }

    private func authorize() {
        status = .waitingForApproval
        command("AUTHORIZE", args: ["client_id": clientID, "scopes": Self.scopes])
    }

    private func apply(voiceSettings data: [String: Any]) {
        if let output = data["output"] as? [String: Any], let v = (output["volume"] as? NSNumber)?.doubleValue,
           pendingVolume == nil, volumeFlush == nil {
            outputVolume = v
        }
        if let m = data["mute"] as? Bool { micMuted = m }
        if let d = data["deaf"] as? Bool { deafened = d }
        onChange?()
    }

    /// OAuth2 token exchange / refresh against discord.com.
    private func exchange(_ params: [String: String]) {
        var form = params
        form["client_id"] = clientID
        form["client_secret"] = clientSecret
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let body = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")

        var request = URLRequest(url: URL(string: "https://discord.com/api/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)

        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self else { return }
                if let token = json?["access_token"] as? String {
                    Keychain.set("discord.accessToken", token)
                    if let refresh = json?["refresh_token"] as? String { Keychain.set("discord.refreshToken", refresh) }
                    self.command("AUTHENTICATE", args: ["access_token": token])
                } else if params["grant_type"] == "refresh_token" {
                    Keychain.set("discord.accessToken", nil)
                    Keychain.set("discord.refreshToken", nil)
                    self.authorize()
                } else {
                    let message = (json?["error_description"] as? String)
                        ?? (json?["error"] as? String)
                        ?? error?.localizedDescription
                        ?? "не удалось получить токен"
                    self.status = .failed(message)
                }
            }
        }.resume()
    }
}
