import AppKit
import CoreAudio
import Darwin

/// One Core Audio "process object": any process that has audio I/O open.
struct AudioProcess {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let isRunningOutput: Bool
}

enum AudioProcesses {
    static func list() -> [AudioProcess] {
        let own = getpid()
        return CA.getArray(CA.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)
            .compactMap { obj in
                guard let pid = CA.get(obj, kAudioProcessPropertyPID, initial: pid_t(-1)), pid > 0, pid != own else {
                    return nil
                }
                let running = (CA.get(obj, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) ?? 0) != 0
                return AudioProcess(objectID: obj, pid: pid,
                                    bundleID: CA.getString(obj, kAudioProcessPropertyBundleID),
                                    isRunningOutput: running)
            }
    }
}

/// The user-facing app a process belongs to.
struct AppIdentity {
    let id: String // bundle ID of the top-level .app
    let name: String
    let url: URL
}

/// Maps a (possibly helper) process to the app the user knows, e.g.
/// "Discord Helper (Renderer)" → Discord, Safari/Raycast WebContent → Safari/Raycast.
enum AppResolver {
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsibleFn: ResponsibleFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()

    private static var cache: [pid_t: AppIdentity?] = [:]

    static func identify(pid: pid_t, bundleID: String?) -> AppIdentity? {
        if let cached = cache[pid] { return cached }
        let result = resolve(pid: pid, bundleID: bundleID)
        cache[pid] = result
        if cache.count > 512 { cache.removeAll() }
        return result
    }

    private static func resolve(pid: pid_t, bundleID: String?) -> AppIdentity? {
        // The responsible process is the app that launched an XPC/helper process.
        var candidates: [pid_t] = []
        if let fn = responsibleFn {
            let r = fn(pid)
            if r > 0 { candidates.append(r) }
        }
        candidates.append(pid)
        var current = pid
        for _ in 0..<8 {
            let parent = parentPID(current)
            guard parent > 1, parent != current else { break }
            candidates.append(parent)
            current = parent
        }
        for candidate in candidates {
            if let url = NSRunningApplication(processIdentifier: candidate)?.bundleURL,
               let identity = identity(forAppAt: url) {
                return identity
            }
        }
        if let bundleID {
            let match = NSWorkspace.shared.runningApplications
                .filter { app in
                    guard let id = app.bundleIdentifier, app.activationPolicy != .prohibited else { return false }
                    return bundleID == id || bundleID.hasPrefix(id + ".")
                }
                .max { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }
            if let url = match?.bundleURL { return identity(forAppAt: url) }
        }
        return nil
    }

    /// Climbs from a nested helper bundle (Foo.app/Contents/Frameworks/Foo Helper.app)
    /// to the outermost .app. Non-.app bundles (XPC services, daemons) are rejected.
    static func identity(forAppAt url: URL) -> AppIdentity? {
        let components = url.standardizedFileURL.pathComponents
        guard let index = components.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        let outer = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...index])))
        guard let id = Bundle(url: outer)?.bundleIdentifier else { return nil }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first
        let name = running?.localizedName
            ?? FileManager.default.displayName(atPath: outer.path).replacingOccurrences(of: ".app", with: "")
        return AppIdentity(id: id, name: name, url: outer)
    }

    private static func parentPID(_ pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return -1 }
        return info.kp_eproc.e_ppid
    }
}
