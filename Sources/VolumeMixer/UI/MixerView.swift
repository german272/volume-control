import AppKit
import CoreAudio
import SwiftUI

struct MixerView: View {
    @ObservedObject var model: MixerModel
    var openSettings: () -> Void
    var close: () -> Void

    private let maxVisibleRows = 7
    private let rowHeight: CGFloat = 58

    var body: some View {
        VStack(spacing: 0) {
            header
            MasterRow(model: model)
                .padding(.bottom, 6)
            Divider().padding(.horizontal, 14)
            if model.captureBlocked { captureBanner }
            appList
            Divider()
            footer
        }
        .frame(width: 380)
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }

    private var header: some View {
        HStack {
            Text("Микшер").font(.system(size: 14, weight: .semibold))
            Spacer()
            Menu {
                ForEach(model.outputDevices) { device in
                    Button {
                        model.selectOutput(device.id)
                    } label: {
                        if device.id == model.currentOutput {
                            Label(device.name, systemImage: "checkmark")
                        } else {
                            Text(device.name)
                        }
                    }
                }
            } label: {
                Label(model.currentOutputName, systemImage: "hifispeaker")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var appList: some View {
        if model.rows.isEmpty {
            Text("Сейчас ни одно приложение не выводит звук")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
        } else if model.rows.count > maxVisibleRows {
            ScrollView(.vertical, showsIndicators: true) { rowsStack }
                .frame(height: rowHeight * CGFloat(maxVisibleRows) + 8)
        } else {
            rowsStack
        }
    }

    private var rowsStack: some View {
        VStack(spacing: 0) {
            ForEach(model.rows) { row in
                AppRowView(row: row, model: model)
                    .frame(height: rowHeight)
            }
        }
        .padding(.vertical, 4)
    }

    private var captureBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("Нет доступа к записи системного звука — громкость отдельных приложений не применяется.")
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
                Button("Открыть настройки") {
                    close()
                    AudioCapturePermission.openSystemSettings()
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private var footer: some View {
        HStack(spacing: 2) {
            Text("⌘F10").font(.system(size: 11)).foregroundStyle(.tertiary)
            Spacer()
            IconButton(systemName: "gearshape", help: "Настройки", action: openSettings)
            IconButton(systemName: "power", help: "Выйти") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

// MARK: - Rows

private struct MasterRow: View {
    @ObservedObject var model: MixerModel

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08))
                Image(systemName: speakerSymbol(volume: model.masterVolume, muted: model.masterMuted))
                    .font(.system(size: 14))
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text("Общая громкость").font(.system(size: 13, weight: .medium))
                Slider(value: Binding(get: { model.masterVolume }, set: { model.setMasterVolume($0) }), in: 0...1)
                    .controlSize(.small)
                    .opacity(model.masterMuted ? 0.45 : 1)
            }
            PercentLabel(value: model.masterVolume)
            IconButton(systemName: speakerSymbol(volume: model.masterVolume, muted: model.masterMuted),
                       help: model.masterMuted ? "Включить звук" : "Выключить звук",
                       tint: model.masterMuted ? .red : nil) { model.toggleMasterMute() }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}

private struct AppRowView: View {
    let row: AppRow
    @ObservedObject var model: MixerModel

    var body: some View {
        HStack(spacing: 10) {
            AppIcon(url: row.bundleURL)
                .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(row.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if row.control != .tap {
                        Text("в приложении")
                            .font(.system(size: 10))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                            .foregroundStyle(Color.accentColor)
                            .help("Громкость меняется внутри самого \(row.name)")
                    }
                    Spacer(minLength: 0)
                }
                subtitle
                Slider(value: Binding(get: { row.volume }, set: { model.setVolume(row.id, $0) }), in: 0...row.maxVolume)
                    .controlSize(.small)
                    .opacity(row.muted ? 0.45 : 1)
            }
            PercentLabel(value: row.volume)
            IconButton(systemName: muteSymbol,
                       help: muteHelp,
                       tint: row.muted ? .red : nil) { model.toggleMute(row.id) }
        }
        .padding(.horizontal, 14)
    }

    @ViewBuilder
    private var subtitle: some View {
        HStack(spacing: 6) {
            if row.isPlaying {
                Circle().fill(Color.green).frame(width: 5, height: 5)
            }
            switch row.control {
            case .spotify:
                Button { model.spotifyPlayPause() } label: {
                    Image(systemName: row.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 9))
                }
                .buttonStyle(.plain)
                .help(row.isPlaying ? "Пауза" : "Играть")
                Text(row.subtitle ?? (row.isPlaying ? "Играет" : "Пауза"))
            case .discord:
                Text(row.muted ? "Звук выключен" : "Голосовой чат")
                Button { model.toggleDiscordMic() } label: {
                    Label(row.micMuted == true ? "микрофон выкл." : "микрофон",
                          systemImage: row.micMuted == true ? "mic.slash.fill" : "mic.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(row.micMuted == true ? Color.red : Color.secondary)
                .help("Вкл/выкл микрофон в Discord")
            case .tap:
                Text(row.isPlaying ? "Играет" : "Тишина")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private var muteSymbol: String {
        if row.control == .discord { return row.muted ? "headphones.slash" : "headphones" }
        return speakerSymbol(volume: row.volume, muted: row.muted)
    }

    private var muteHelp: String {
        if row.control == .discord { return row.muted ? "Включить звук в Discord" : "Выключить звук в Discord (deafen)" }
        return row.muted ? "Включить звук" : "Выключить звук"
    }
}

// MARK: - Small components

private func speakerSymbol(volume: Double, muted: Bool) -> String {
    if muted || volume <= 0.001 { return "speaker.slash.fill" }
    if volume < 0.34 { return "speaker.wave.1.fill" }
    if volume < 0.67 { return "speaker.wave.2.fill" }
    return "speaker.wave.3.fill"
}

private struct PercentLabel: View {
    let value: Double
    var body: some View {
        Text("\(Int((value * 100).rounded()))%")
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 38, alignment: .trailing)
    }
}

private struct IconButton: View {
    let systemName: String
    let help: String
    var tint: Color?
    let action: () -> Void
    @State private var hovering = false

    init(systemName: String, help: String, tint: Color? = nil, action: @escaping () -> Void) {
        self.systemName = systemName
        self.help = help
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13))
                .frame(width: 26, height: 26)
                .foregroundStyle(tint ?? Color.secondary)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

private struct AppIcon: View {
    let url: URL?
    private static var cache: [URL: NSImage] = [:]

    var body: some View {
        if let image = icon {
            Image(nsImage: image).resizable().interpolation(.high)
        } else {
            RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.08))
                .overlay(Image(systemName: "app").foregroundStyle(.secondary))
        }
    }

    private var icon: NSImage? {
        guard let url else { return nil }
        if let cached = Self.cache[url] { return cached }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        Self.cache[url] = image
        return image
    }
}

struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
