import Foundation

/// Generated offline from all nine pinned, source-zero-aligned phone voice stems.
/// Unity float32 mix preserves over-full-scale samples; the operator gain is explicit.
enum CantamusChoirAsset {
    static let file = "cantamus-choir.wav"
    static let sha256 = "cba465d7d67fb835c51dabe2846cffe268f92579c8924256166806303725123a"
    static let frameCount = 21_208_534
    static let sampleRate = 48_000.0
    static let duration = Double(frameCount) / sampleRate
    static let parts = ["soprano_shadow", "alto_shadow", "baritone_shadow", "soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l"]
}
