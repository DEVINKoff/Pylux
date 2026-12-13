// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Console-style dock shown under the stream when the video is pinned to the top edge.
// Original design: dark glass tiles for live stats, round glowing controls on the right.

import GameController
import SwiftUI
import UIKit

// MARK: - Layout settings

enum VideoPosition: String, CaseIterable, Identifiable {
    case center, top
    var id: String { rawValue }
    var label: String { self == .top ? "Top edge (dock below)" : "Centered" }
}

enum StreamLayoutSettings {
    static let positionKey = "layout.videoPosition"
    static let dockKey = "layout.consoleDock"
    static let roundedKey = "layout.roundedCorners"

    /// The panel's own corner radius (so the picture matches the iPad's screen corners).
    static var displayCornerRadius: CGFloat {
        let screen = UIScreen.main
        let sel = NSSelectorFromString("_displayCornerRadius")
        if screen.responds(to: sel), let r = screen.value(forKey: "_displayCornerRadius") as? CGFloat, r > 0 {
            return r
        }
        return 18
    }
}

/// Settings → Stream Layout.
struct StreamLayoutSettingsSection: View {
    @AppStorage(StreamLayoutSettings.positionKey) private var position: String = VideoPosition.top.rawValue
    @AppStorage(StreamLayoutSettings.dockKey) private var dock: Bool = true
    @AppStorage(StreamLayoutSettings.roundedKey) private var rounded: Bool = true

    var body: some View {
        Section {
            Picker("Video position", selection: $position) {
                ForEach(VideoPosition.allCases) { Text($0.label).tag($0.rawValue) }
            }
            Toggle("Console dock", isOn: $dock)
                .disabled(position != VideoPosition.top.rawValue)
            Toggle("Rounded picture corners", isOn: $rounded)
        } header: {
            Text("Stream Layout")
        } footer: {
            Text("Top edge pushes the 16:9 picture flush to the top of the screen, so all the spare space on an iPad's taller display collects at the bottom. The console dock fills that space with live stats and controls. Rounded corners match the picture to your iPad's screen corners. Both apply in Fit mode.")
        }
    }
}

// MARK: - Dock

struct ConsoleDockView: View {
    let metrics: StreamMetrics?
    let dropsPerSecond: Int
    let enhancerStatus: String
    let pipAvailable: Bool
    @Binding var onScreenControls: Bool
    @Binding var touchpadOnly: Bool
    @Binding var displayMode: DisplayMode
    var onButton: (UInt32) -> Void
    var onPiP: () -> Void
    var onDisconnect: () -> Void

    @AppStorage(EnhancementSettings.frameGenKey) private var frameGen: Bool = false
    @AppStorage(EnhancementSettings.upscaleKey) private var upscaleRaw: String = UpscaleMode.auto.rawValue

    @State private var now = Date()
    private let clock = Timer.publish(every: 15, on: .main, in: .common).autoconnect()

    // DualSense / chiaki button bits.
    private static let btnOptions: UInt32 = 1 << 12
    private static let btnCreate: UInt32 = 1 << 13
    private static let btnTouchpad: UInt32 = 1 << 14
    private static let btnHome: UInt32 = 1 << 15

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 120
            HStack(alignment: .center, spacing: 14) {
                statsCluster(compact: compact)
                Spacer(minLength: 8)
                statusCard(compact: compact)
                Spacer(minLength: 8)
                controlsCluster(compact: compact)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, compact ? 8 : 14)
            .frame(width: geo.size.width, height: geo.size.height)
            .background(dockBackground)
        }
        .onReceive(clock) { now = $0 }
    }

    private var dockBackground: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.04, green: 0.06, blue: 0.13), .black],
                           startPoint: .top, endPoint: .bottom)
            // Soft blue bloom, like light spilling off the picture above.
            RadialGradient(colors: [Color(red: 0.18, green: 0.36, blue: 0.95).opacity(0.22), .clear],
                           center: .top, startRadius: 4, endRadius: 520)
            Rectangle().fill(.white.opacity(0.10)).frame(height: 0.5)
        }
    }

    // MARK: Stats

    private func statsCluster(compact: Bool) -> some View {
        let m = metrics
        return HStack(spacing: 10) {
            StatTile(icon: "speedometer", value: m.map { String(format: "%.0f", $0.fps) } ?? "–",
                     unit: "FPS", tint: fpsTint(m?.fps), compact: compact)
            StatTile(icon: "timer", value: m.map { $0.rttMs > 0 ? String(format: "%.0f", $0.rttMs) : "–" } ?? "–",
                     unit: "ms", tint: latencyTint(m?.rttMs), compact: compact)
            StatTile(icon: "antenna.radiowaves.left.and.right", value: m.map { String(format: "%.1f", $0.bitrateMbps) } ?? "–",
                     unit: "Mbps", tint: .white, compact: compact)
            StatTile(icon: "waveform.path.ecg", value: m.map { String(format: "%.1f", $0.packetLoss * 100) } ?? "–",
                     unit: "% loss · \(dropsPerSecond) drop/s", tint: lossTint(m?.packetLoss), compact: compact)
            StatTile(icon: "sparkles.tv", value: m.map { "\($0.height)p" } ?? "–",
                     unit: enhancerStatus.isEmpty ? "native" : enhancerStatus, tint: .white, compact: compact)
        }
    }

    private func fpsTint(_ v: Double?) -> Color {
        guard let v else { return .white }
        return v >= 55 ? .white : (v >= 28 ? .yellow : .orange)
    }
    private func latencyTint(_ v: Double?) -> Color {
        guard let v, v > 0 else { return .white }
        return v < 40 ? .green : (v < 80 ? .yellow : .orange)
    }
    private func lossTint(_ v: Double?) -> Color {
        guard let v else { return .white }
        return v < 0.01 ? .white : (v < 0.05 ? .yellow : .orange)
    }

    // MARK: Status card (clock, controller, iPad battery)

    private func statusCard(compact: Bool) -> some View {
        let pad = GCController.current ?? GCController.controllers().first
        let padName = pad?.vendorName ?? "Touch controls"
        let padBattery = pad?.battery.map { Int(($0.batteryLevel * 100).rounded()) }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let ipadBattery = UIDevice.current.batteryLevel >= 0 ? Int((UIDevice.current.batteryLevel * 100).rounded()) : nil

        return VStack(alignment: .leading, spacing: compact ? 2 : 6) {
            Text(now, style: .time)
                .font(.system(size: compact ? 20 : 28, weight: .light, design: .rounded))
                .monospacedDigit()
            Label {
                Text(padBattery.map { "\(padName) · \($0)%" } ?? padName).lineLimit(1)
            } icon: { Image(systemName: "gamecontroller.fill") }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.75))
            if let ipadBattery, !compact {
                Label("iPad \(ipadBattery)%", systemImage: batteryIcon(ipadBattery))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(minWidth: 150, alignment: .leading)
    }

    private func batteryIcon(_ pct: Int) -> String {
        switch pct {
        case 75...: return "battery.100"
        case 50..<75: return "battery.75"
        case 25..<50: return "battery.50"
        default: return "battery.25"
        }
    }

    // MARK: Controls

    private func controlsCluster(compact: Bool) -> some View {
        let size: CGFloat = compact ? 40 : 50
        return VStack(spacing: compact ? 6 : 10) {
            HStack(spacing: 10) {
                DockButton(icon: "house.fill", label: "Home", size: size, compact: compact) { onButton(Self.btnHome) }
                DockButton(icon: "square.and.arrow.up", label: "Create", size: size, compact: compact) { onButton(Self.btnCreate) }
                DockButton(icon: "line.3.horizontal", label: "Options", size: size, compact: compact) { onButton(Self.btnOptions) }
                DockButton(icon: "hand.tap.fill", label: "Touchpad", size: size, compact: compact) { onButton(Self.btnTouchpad) }
                DockButton(icon: "power", label: "Leave", size: size, compact: compact, tint: .red) { onDisconnect() }
            }
            HStack(spacing: 10) {
                DockButton(icon: "gamecontroller", label: "On-screen", size: size, compact: compact, active: onScreenControls) {
                    onScreenControls.toggle()
                }
                DockButton(icon: "rectangle.and.hand.point.up.left", label: "Pad only", size: size, compact: compact, active: touchpadOnly) {
                    touchpadOnly.toggle()
                }
                DockButton(icon: displayIcon, label: displayMode.rawValue, size: size, compact: compact) {
                    let all = DisplayMode.allCases
                    displayMode = all[(all.firstIndex(of: displayMode)! + 1) % all.count]
                }
                DockButton(icon: "wand.and.stars", label: upscaleShort, size: size, compact: compact,
                           active: upscaleRaw != UpscaleMode.off.rawValue) {
                    let all = UpscaleMode.allCases
                    let cur = UpscaleMode(rawValue: upscaleRaw) ?? .auto
                    upscaleRaw = all[(all.firstIndex(of: cur)! + 1) % all.count].rawValue
                }
                DockButton(icon: "film.stack", label: "Frame gen", size: size, compact: compact, active: frameGen) {
                    frameGen.toggle()
                }
                .disabled(!EnhancementSettings.frameGenSupported)
                if pipAvailable {
                    DockButton(icon: "pip.enter", label: "PiP", size: size, compact: compact) { onPiP() }
                }
            }
        }
    }

    private var displayIcon: String {
        switch displayMode {
        case .fit: return "rectangle.arrowtriangle.2.inward"
        case .zoom: return "arrow.up.left.and.arrow.down.right"
        case .stretch: return "arrow.left.and.right"
        }
    }

    private var upscaleShort: String {
        switch UpscaleMode(rawValue: upscaleRaw) ?? .auto {
        case .off: return "Scale off"
        case .auto: return "Auto"
        case .ml: return "ML"
        case .metalFX: return "MetalFX"
        }
    }
}

// MARK: - Pieces

private struct StatTile: View {
    let icon: String
    let value: String
    let unit: String
    let tint: Color
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 1 : 4) {
            Image(systemName: icon)
                .font(.system(size: compact ? 11 : 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.system(size: compact ? 18 : 26, weight: .light, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(unit)
                .font(.system(size: compact ? 9 : 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 6 : 10)
        .frame(width: compact ? 82 : 100, alignment: .leading)
        .liquidGlass(in: RoundedRectangle(cornerRadius: compact ? 12 : 16, style: .continuous))
    }
}

private struct DockButton: View {
    let icon: String
    let label: String
    let size: CGFloat
    let compact: Bool
    var tint: Color = .white
    var active: Bool = false
    let action: () -> Void

    @State private var pressed = false

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: size * 0.38, weight: .medium))
                    .foregroundStyle(active ? .black : tint)
                    .frame(width: size, height: size)
                    .background(Circle().fill(active ? Color.white : Color.white.opacity(0.08)))
                    .liquidGlass(in: Circle(), interactive: true)
                    .overlay(Circle().stroke(.white.opacity(pressed ? 0.95 : 0.18), lineWidth: pressed ? 2 : 0.5))
                    .shadow(color: .white.opacity(pressed ? 0.55 : 0), radius: 10)
                if !compact {
                    Text(label)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .scaleEffect(pressed ? 1.08 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: pressed)
        }
        .buttonStyle(PressTracker(pressed: $pressed))
        .accessibilityLabel(label)
    }
}

/// Exposes the button's pressed state so the dock can draw the glow ring.
private struct PressTracker: ButtonStyle {
    @Binding var pressed: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { pressed = $0 }
    }
}
