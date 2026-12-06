import AppKit
import SwiftUI

/// `VolumeMixer --snapshot <out.png> [--set <bundleID>=<0...1>]...`
/// Renders the real mixer panel off-screen and prints the model state, then quits.
/// Used to check the UI and per-app volume without driving the screen.
enum DebugSnapshot {
    static func run(model: MixerModel) {
        let args = CommandLine.arguments
        let out = args.firstIndex(of: "--snapshot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            ?? "/tmp/volumemixer-snapshot.png"
        model.panelVisible = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            for (i, arg) in args.enumerated() where arg == "--set" && args.indices.contains(i + 1) {
                let parts = args[i + 1].split(separator: "=")
                if parts.count == 2, let v = Double(parts[1]) { model.setVolume(String(parts[0]), v) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                print("output: \(model.currentOutputName)  master: \(Int(model.masterVolume * 100))%  muted: \(model.masterMuted)")
                print("captureBlocked: \(model.captureBlocked)  capturePermission: \(AudioCapturePermission.status)")
                for row in model.rows {
                    print("row \(row.id) [\(row.control)] \(row.name) vol=\(Int(row.volume * 100))% muted=\(row.muted) playing=\(row.isPlaying) \(row.subtitle ?? "")")
                }
                print("taps: \(model.activeTaps)")
                print("discord: \(model.discord.status.text)")

                let view = NSHostingView(rootView: MixerView(model: model, openSettings: {}, close: {}))
                let size = view.fittingSize
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                      backing: .buffered, defer: false)
                window.contentView = view
                window.appearance = NSAppearance(named: .darkAqua)
                view.frame = NSRect(origin: .zero, size: size)
                view.layoutSubtreeIfNeeded()
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                    print("snapshot: \(out)")
                }
                model.shutdown()
                exit(0)
            }
        }
    }
}
