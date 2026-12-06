import AppKit
import Foundation

/// Controls Spotify's own volume through its AppleScript dictionary,
/// so the slider in the mixer and the one inside Spotify are the same thing.
final class SpotifyController {
    static let bundleID = "com.spotify.client"

    struct State: Equatable {
        var volume: Int // 0...100
        var isPlaying: Bool
        var track: String
        var artist: String
    }

    enum Failure: Error, Equatable { case notAuthorized, other(String) }

    private let queue = DispatchQueue(label: "VolumeMixer.spotify", qos: .userInitiated)
    private let lock = NSLock()
    private var pendingVolume: Int?
    private var volumeWriteScheduled = false

    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
    }

    /// Reads volume and now-playing info. Completion runs on the main queue.
    func fetch(_ completion: @escaping (Result<State, Failure>) -> Void) {
        guard isRunning else { return }
        queue.async {
            let script = """
            tell application id "\(Self.bundleID)"
                set v to sound volume
                set s to (player state as string)
                set t to ""
                set a to ""
                try
                    set t to name of current track
                    set a to artist of current track
                end try
                return {v, s, t, a}
            end tell
            """
            let result = Self.run(script)
            DispatchQueue.main.async {
                switch result {
                case .success(let d):
                    guard let d, d.numberOfItems >= 4 else { return completion(.failure(.other("unexpected reply"))) }
                    completion(.success(State(
                        volume: Int(d.atIndex(1)?.int32Value ?? 0),
                        isPlaying: d.atIndex(2)?.stringValue == "playing",
                        track: d.atIndex(3)?.stringValue ?? "",
                        artist: d.atIndex(4)?.stringValue ?? ""
                    )))
                case .failure(let f):
                    completion(.failure(f))
                }
            }
        }
    }

    /// Coalesces rapid slider updates: only the latest value is sent.
    func setVolume(_ value: Int) {
        guard isRunning else { return }
        lock.lock()
        pendingVolume = max(0, min(100, value))
        let schedule = !volumeWriteScheduled
        volumeWriteScheduled = true
        lock.unlock()
        guard schedule else { return }
        queue.async { [self] in
            lock.lock()
            let v = pendingVolume
            pendingVolume = nil
            volumeWriteScheduled = false
            lock.unlock()
            guard let v else { return }
            _ = Self.run("tell application id \"\(Self.bundleID)\" to set sound volume to \(v)")
        }
    }

    func playPause() { command("playpause") }
    func next() { command("next track") }
    func previous() { command("previous track") }

    private func command(_ cmd: String) {
        guard isRunning else { return }
        queue.async { _ = Self.run("tell application id \"\(Self.bundleID)\" to \(cmd)") }
    }

    private static func run(_ source: String) -> Result<NSAppleEventDescriptor?, Failure> {
        var error: NSDictionary?
        let script = NSAppleScript(source: source)
        let result = script?.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -1743 || code == -10004 { return .failure(.notAuthorized) }
            return .failure(.other(error[NSAppleScript.errorMessage] as? String ?? "AppleScript error \(code)"))
        }
        return .success(result)
    }
}
