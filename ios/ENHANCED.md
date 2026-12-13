# Pylux+ (iPad enhanced fork)

Branch 'feature/ipad-enhance' adds, on top of upstream Pylux:

- **Upscaler**: Settings → Image Enhancement → Upscaler.
  - *ML Super Resolution* uses VideoToolbox 'VTLowLatencySuperResolutionScaler' (iPadOS 26+).
  - *MetalFX* uses 'MTLFXSpatialScaler' and runs on any Apple GPU.
  - *Auto* (default) picks ML when the device supports it, otherwise MetalFX.
  - The default stream resolution is now 1080p, so the upscaler has a full-detail source.
- **Frame generation** (optional, off by default): VideoToolbox 'VTLowLatencyFrameInterpolation'
  inserts one ML frame between real frames when the stream runs below the display rate
  (30 fps → 60 fps on a 60 Hz iPad). It adds about half a source frame of latency.
- **Liquid Glass** styling for console cards, buttons, the in-stream bar and the stats pill
  (iPadOS 26+, with a material fallback on older versions).
- **Unsigned IPA CI**: '.github/workflows/build-ios-ipa.yml' builds 'Pylux-Plus-*-unsigned.ipa'
  for AltStore, SideStore or Sideloadly, with no Apple developer account needed.

Code: 'ios/Pylux/Services/StreamEnhancer.swift', 'ios/Pylux/Views/EnhancementSettingsView.swift',
and a small 'enhanceHandler' hook in 'ios/Pylux/Bridge/VideoDecoder.m'.
