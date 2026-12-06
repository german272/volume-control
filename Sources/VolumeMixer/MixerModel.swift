import AppKit
import AudioToolbox
import CoreAudio
import Foundation

struct AppRow: Identifiable, Equatable {
    enum Control: Equatable { case tap, spotify, discord }

    let id: String
    var name: String
    var bundleURL: URL?
    var isPlaying: Bool
    var control: Control
    var volume: Double // 1.0 == 100 %
    var maxVolume: Double
    var muted: Bool
    var subtitle: String?
    var micMuted: Bool? // Discord only
}

/// Per-app settings for apps controlled through a tap, persisted by bundle ID.
private struct AppSetting: Codable {
    var volume: Double = 1
    var muted = false
    var volumeBeforeMute: Double? // Spotify: its own volume before we muted it
}

final class MixerModel: ObservableObject {
    @Published private(set) var rows: [AppRow] = []
    @Published private(set) var outputDevices: [OutputDevice] = []
    @Published private(set) var currentOutput = AudioDeviceID(kAudioObjectUnknown)
    @Published private(set) var masterVolume: Double = 0
    @Published private(set) var masterMuted = false
    @Published private(set) var captureBlocked = false
    @Published private(set) var spotifyNeedsPermission = false

    @Published var spotifyEnabled: Bool {
        didSet { UserDefaults.standard.set(spotifyEnabled, forKey: "spotify.enabled"); fetchSpotify(); update() }
    }

    @Published var discordEnabled: Bool {
        didSet {
            UserDefaults.standard.set(discordEnabled, forKey: "discord.enabled")
            discordEnabled ? discord.start() : discord.stop()
            update()
        }
    }

    let spotify = SpotifyController()
    let discord = DiscordController()

    private struct Group {
        var name: String
        var bundleURL: URL?
        var objects: [AudioObjectID]
        var playing: Bool
    }

    private var groups: [String: Group] = [:]
    private var order: [String] = []
    private var settings: [String: AppSetting] = [:]
    private var taps: [String: ProcessTap] = [:]
    private var lastPlayed: [String: Date] = [:]
    /// Apps that played within this window stay in the list after they go quiet.
    private let recentWindow: TimeInterval = 30 * 60
    private var spotifyState: SpotifyController.State?
    private var systemListeners: [CAListener] = []
    private var deviceListeners: [CAListener] = []
    private var pollTimer: Timer?
    private var tapCleanup: DispatchWorkItem?
    private var capturePermissionRequested = false
    private var workspaceObservers: [NSObjectProtocol] = []

    var panelVisible = false {
        didSet {
            guard panelVisible != oldValue else { return }
            pollTimer?.invalidate()
            pollTimer = nil
            if panelVisible {
                order = [] // re-sort when the panel opens; keep rows still while it's open
                refreshAll()
                pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    self?.refreshProcesses()
                    self?.fetchSpotify()
                }
            }
        }
    }

    init() {
        let defaults = UserDefaults.standard
        spotifyEnabled = defaults.object(forKey: "spotify.enabled") as? Bool ?? true
        discordEnabled = defaults.object(forKey: "discord.enabled") as? Bool ?? false
        if let data = defaults.data(forKey: "appSettings"),
           let saved = try? JSONDecoder().decode([String: AppSetting].self, from: data) {
            settings = saved
        }

        discord.onChange = { [weak self] in self?.update() }
        if discordEnabled { discord.start() }

        systemListeners = [
            CAListener(CA.system, kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.refreshProcesses() },
            CAListener(CA.system, kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in self?.outputChanged() },
            CAListener(CA.system, kAudioHardwarePropertyDevices) { [weak self] in self?.refreshDevices() },
        ]
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshProcesses()
                self?.fetchSpotify()
            })
        }

        outputChanged()
        fetchSpotify()
    }

    // MARK: Refresh

    func refreshAll() {
        refreshDevices()
        refreshMaster()
        refreshProcesses()
        fetchSpotify()
    }

    private func refreshDevices() {
        outputDevices = AudioDevices.outputDevices()
    }

    private func outputChanged() {
        currentOutput = AudioDevices.defaultOutput()
        deviceListeners = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute].map {
            CAListener(currentOutput, $0, scope: kAudioObjectPropertyScopeOutput) { [weak self] in self?.refreshMaster() }
        }
        refreshDevices()
        refreshMaster()
        // Taps are bound to an output device, so rebuild them all on the new one.
        taps.removeAll()
        refreshProcesses()
    }

    private func refreshMaster() {
        masterVolume = Double(AudioDevices.volume(currentOutput) ?? 1)
        masterMuted = AudioDevices.isMuted(currentOutput)
    }

    private func refreshProcesses() {
        var newGroups: [String: Group] = [:]
        let ownID = Bundle.main.bundleIdentifier
        for process in AudioProcesses.list() {
            guard let app = AppResolver.identify(pid: process.pid, bundleID: process.bundleID),
                  app.id != ownID else { continue }
            var group = newGroups[app.id] ?? Group(name: app.name, bundleURL: app.url, objects: [], playing: false)
            group.objects.append(process.objectID)
            group.playing = group.playing || process.isRunningOutput
            newGroups[app.id] = group
        }
        let now = Date()
        for (id, group) in newGroups where group.playing { lastPlayed[id] = now }
        groups = newGroups
        update()
    }

    private func fetchSpotify() {
        guard spotifyEnabled, spotify.isRunning else {
            if spotifyState != nil { spotifyState = nil; update() }
            return
        }
        spotify.fetch { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let state):
                self.spotifyNeedsPermission = false
                if state != self.spotifyState {
                    self.spotifyState = state
                    var s = self.settings[SpotifyController.bundleID] ?? AppSetting()
                    if s.muted && state.volume > 0 { // unmuted from inside Spotify
                        s.muted = false
                        s.volumeBeforeMute = nil
                        self.settings[SpotifyController.bundleID] = s
                        self.save()
                    }
                    self.update()
                }
            case .failure(let failure):
                self.spotifyNeedsPermission = failure == .notAuthorized
                if self.spotifyState != nil { self.spotifyState = nil; self.update() }
            }
        }
    }

    // MARK: Control routing

    private func control(for id: String) -> AppRow.Control {
        if id == SpotifyController.bundleID, spotifyEnabled, spotifyState != nil, spotify.isRunning { return .spotify }
        if id == DiscordController.bundleID, discordEnabled, discord.status == .ready { return .discord }
        return .tap
    }

    private func setting(_ id: String) -> AppSetting { settings[id] ?? AppSetting() }

    private func update() {
        reconcileTaps()
        rebuildRows()
    }

    private func rebuildRows() {
        // Only apps worth showing: playing now or recently, adjusted by the user, or Spotify/Discord.
        let now = Date()
        var ids = Set(groups.keys.filter { id in
            let s = setting(id)
            return groups[id]!.playing
                || now.timeIntervalSince(lastPlayed[id] ?? .distantPast) < recentWindow
                || s.muted || s.volume < 0.995
                || id == SpotifyController.bundleID || id == DiscordController.bundleID
        })
        if control(for: SpotifyController.bundleID) == .spotify { ids.insert(SpotifyController.bundleID) }
        if control(for: DiscordController.bundleID) == .discord { ids.insert(DiscordController.bundleID) }

        var result: [String: AppRow] = [:]
        for id in ids {
            let group = groups[id]
            let control = control(for: id)
            let s = setting(id)
            var row = AppRow(
                id: id,
                name: group?.name ?? Self.appName(id),
                bundleURL: group?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
                isPlaying: group?.playing ?? false,
                control: control,
                volume: s.volume,
                maxVolume: 1,
                muted: s.muted,
                subtitle: nil
            )
            switch control {
            case .spotify:
                guard let state = spotifyState else { break }
                row.volume = s.muted ? (s.volumeBeforeMute ?? 0) : Double(state.volume) / 100
                row.isPlaying = state.isPlaying
                if !state.track.isEmpty {
                    row.subtitle = state.artist.isEmpty ? state.track : "\(state.artist) — \(state.track)"
                }
            case .discord:
                row.volume = discord.outputVolume / 100
                row.maxVolume = 2
                row.muted = discord.deafened
                row.micMuted = discord.micMuted
            case .tap:
                break
            }
            result[id] = row
        }

        // Stable order while the panel is open: known rows keep their place, new ones go last.
        order = order.filter { result[$0] != nil }
        let newIDs = result.keys.filter { !order.contains($0) }.sorted { a, b in
            let ra = result[a]!, rb = result[b]!
            let pa = Self.priority(ra), pb = Self.priority(rb)
            if pa != pb { return pa < pb }
            return ra.name.localizedCaseInsensitiveCompare(rb.name) == .orderedAscending
        }
        order += newIDs
        let newRows = order.compactMap { result[$0] }
        if newRows != rows { rows = newRows }
    }

    private static func priority(_ row: AppRow) -> Int {
        if row.isPlaying { return 0 }
        if row.control != .tap { return 1 }
        return 2
    }

    private static func appName(_ bundleID: String) -> String {
        switch bundleID {
        case SpotifyController.bundleID: "Spotify"
        case DiscordController.bundleID: "Discord"
        default:
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
                ?? bundleID
        }
    }

    // MARK: Taps

    private func reconcileTaps() {
        let outputID = currentOutput
        guard let outputUID = AudioDevices.uid(outputID) else { return }
        var blocked = false
        var removable = false

        for (id, group) in groups {
            let s = setting(id)
            let gain = Float(s.muted ? 0 : s.volume)
            let needsTap = control(for: id) == .tap && gain < 0.995 && !group.objects.isEmpty

            guard needsTap else {
                if let tap = taps[id] {
                    tap.gain = 1 // back to full volume right away; drop the tap a bit later
                    removable = true
                }
                continue
            }

            switch AudioCapturePermission.status {
            case .authorized:
                break
            case .unknown:
                requestCapturePermission()
                continue
            case .denied:
                blocked = true
                continue
            }

            let objects = group.objects.sorted()
            if let tap = taps[id], tap.processObjects == objects, tap.outputUID == outputUID {
                tap.gain = gain
            } else {
                taps[id] = nil
                do {
                    taps[id] = try ProcessTap(processObjects: objects, outputDevice: outputID,
                                              outputUID: outputUID, gain: gain)
                } catch {
                    NSLog("VolumeMixer: tap for \(id) failed: \(error)")
                }
            }
        }

        for id in taps.keys where groups[id] == nil { taps[id] = nil }
        if captureBlocked != blocked { captureBlocked = blocked }
        if removable { scheduleTapCleanup() }
    }

    /// Removing a tap is debounced so dragging across 100 % doesn't rebuild it on every tick.
    private func scheduleTapCleanup() {
        tapCleanup?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            for (id, tap) in self.taps where tap.gain >= 0.995 { self.taps[id] = nil }
        }
        tapCleanup = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func requestCapturePermission() {
        guard !capturePermissionRequested else { return }
        capturePermissionRequested = true
        AudioCapturePermission.request { [weak self] _ in
            self?.capturePermissionRequested = false
            self?.update()
        }
    }

    func recheckCapturePermission() {
        update()
    }

    // MARK: User actions

    func setVolume(_ id: String, _ value: Double) {
        switch control(for: id) {
        case .spotify:
            var s = setting(id)
            s.muted = false
            s.volumeBeforeMute = nil
            settings[id] = s
            spotifyState?.volume = Int((value * 100).rounded())
            spotify.setVolume(Int((value * 100).rounded()))
        case .discord:
            discord.setOutputVolume(value * 100)
        case .tap:
            var s = setting(id)
            s.volume = max(0, min(1, value))
            s.muted = false
            settings[id] = s
            if let tap = taps[id] { tap.gain = Float(s.volume) } // fast path while dragging
        }
        save()
        update()
    }

    func toggleMute(_ id: String) {
        switch control(for: id) {
        case .spotify:
            var s = setting(id)
            if s.muted {
                let restore = s.volumeBeforeMute ?? 0.5
                s.muted = false
                s.volumeBeforeMute = nil
                spotifyState?.volume = Int(restore * 100)
                spotify.setVolume(Int(restore * 100))
            } else {
                s.muted = true
                s.volumeBeforeMute = Double(spotifyState?.volume ?? 50) / 100
                spotifyState?.volume = 0
                spotify.setVolume(0)
            }
            settings[id] = s
        case .discord:
            discord.setDeafened(!discord.deafened)
        case .tap:
            var s = setting(id)
            s.muted.toggle()
            settings[id] = s
        }
        save()
        update()
    }

    func toggleDiscordMic() {
        discord.setMicMuted(!discord.micMuted)
    }

    func spotifyPlayPause() {
        spotify.playPause()
        spotifyState?.isPlaying.toggle()
        rebuildRows()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.fetchSpotify() }
    }

    func setMasterVolume(_ value: Double) {
        if masterMuted, value > 0 { AudioDevices.setMuted(currentOutput, false) }
        AudioDevices.setVolume(currentOutput, Float(value))
        masterVolume = value
    }

    func toggleMasterMute() {
        AudioDevices.setMuted(currentOutput, !masterMuted)
        refreshMaster()
    }

    func selectOutput(_ id: AudioDeviceID) {
        AudioDevices.setDefaultOutput(id)
    }

    var currentOutputName: String {
        outputDevices.first { $0.id == currentOutput }?.name ?? AudioDevices.name(currentOutput)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "appSettings")
        }
    }

    var activeTaps: [String: Float] { taps.mapValues(\.gain) }

    /// Restores every app's original output before quitting.
    func shutdown() {
        taps.removeAll()
    }
}
