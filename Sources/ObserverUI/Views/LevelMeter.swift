import SwiftUI

/// A segmented peak meter on a 60 dB scale (drawn with shapes, so it renders off-screen too).
struct LevelMeter: View {
    let label: String
    /// Linear peak amplitude 0...1.
    let peak: Double
    var dimmed = false

    private static let segments = 24

    /// Fraction of the meter lit for a linear peak: -60 dBFS..0 dBFS → 0...1.
    nonisolated static func fill(_ peak: Double) -> Double {
        let decibels = 20 * log10(max(peak, 1e-6))
        return min(1, max(0, (decibels + 60) / 60))
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            HStack(spacing: 2) {
                let lit = Int((Self.fill(peak) * Double(Self.segments)).rounded())
                ForEach(0..<Self.segments, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(index < lit ? color(index) : Color.secondary.opacity(0.18))
                }
            }
            .frame(height: 8)
            .opacity(dimmed ? 0.4 : 1)
        }
        .accessibilityElement()
        .accessibilityLabel("\(label) level")
        .accessibilityValue("\(Int(Self.fill(peak) * 100)) percent")
    }

    private func color(_ index: Int) -> Color {
        let position = Double(index) / Double(Self.segments)
        if position > 0.9 { return .red }
        if position > 0.75 { return .orange }
        return .green
    }
}
