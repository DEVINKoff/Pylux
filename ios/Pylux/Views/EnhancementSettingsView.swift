// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Settings for the upscaler and frame generation (see StreamEnhancer.swift).

import SwiftUI

struct EnhancementSettingsSection: View {
    @AppStorage(EnhancementSettings.upscaleKey) private var upscaleRaw: String = UpscaleMode.auto.rawValue
    @AppStorage(EnhancementSettings.frameGenKey) private var frameGen: Bool = false

    private let mlOK = EnhancementSettings.mlUpscaleSupported
    private let fxOK = EnhancementSettings.metalFXSupported
    private let fgOK = EnhancementSettings.frameGenSupported

    var body: some View {
        Section {
            Picker("Upscaler", selection: $upscaleRaw) {
                ForEach(UpscaleMode.allCases) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }

            Toggle(isOn: $frameGen) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Frame Generation")
                    Text(fgOK
                         ? "Doubles 30 fps games to 60 fps. Adds ~16 ms of latency. Has no effect on 60 fps streams because the screen tops out at \(UIScreen.main.maximumFramesPerSecond) Hz."
                         : "Needs iPadOS 26 or later.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!fgOK)

            capabilityRow
        } header: {
            Text("Image Enhancement")
        } footer: {
            Text("Stream at 1080p for the best result. The upscaler sharpens the 1080p picture to your iPad's native resolution; ML Super Resolution looks best, MetalFX uses less battery.")
        }
    }

    @ViewBuilder
    private var capabilityRow: some View {
        let row = HStack(spacing: 10) {
            badge("ML upscale", mlOK)
            badge("MetalFX", fxOK)
            badge("Frame gen", fgOK)
        }
        .font(.caption.weight(.medium))
        .padding(.vertical, 6)
        .padding(.horizontal, 10)

        if #available(iOS 26.0, *) {
            GlassEffectContainer { row.glassEffect(.regular, in: .capsule) }
        } else {
            row.background(.ultraThinMaterial, in: Capsule())
        }
    }

    private func badge(_ title: String, _ ok: Bool) -> some View {
        Label(title, systemImage: ok ? "checkmark.circle.fill" : "xmark.circle")
            .foregroundStyle(ok ? Color.green : Color.secondary)
    }
}

// MARK: - Liquid Glass helpers (iPadOS 26+, graceful fallback on older systems)

extension View {
    /// Liquid Glass surface in the given shape; falls back to a translucent material.
    @ViewBuilder
    func liquidGlass<S: Shape>(in shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }

    /// Prominent (tinted) Liquid Glass button; .borderedProminent before iPadOS 26.
    @ViewBuilder
    func liquidGlassProminentButton() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }

    /// Regular Liquid Glass button; .bordered before iPadOS 26.
    @ViewBuilder
    func liquidGlassButton() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}
