import SwiftUI

/// Top-left diagnostics overlay drawn above both player modes. Text only: it
/// never becomes focusable and never participates in hit testing, so remote
/// and touch input keep reaching the player controls underneath.
struct PlayerStatsHUD: View {
    let stats: PlaybackStats?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("播放信息")
                .font(.system(size: 22, weight: .bold, design: .monospaced))
                .foregroundStyle(Color.cinemaGold)
            if let stats {
                ForEach(Array(PlaybackStatsFormatter.lines(for: stats).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 22, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
            } else {
                Text("正在读取播放信息…")
                    .font(.system(size: 22, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(maxWidth: 1180, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        )
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("播放信息")
    }
}
