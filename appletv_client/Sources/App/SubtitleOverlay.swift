import AVFoundation
import SwiftUI

/// AVPlayer has no easy way to attach a standalone WebVTT file to a direct or
/// transcoded movie, so draw the active cue above the video and read the
/// player's clock directly. It never receives focus, keeping the system
/// transport controls usable.
struct SubtitleOverlay: View {
    let player: AVPlayer
    let cues: [SubtitleCue]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            if let cue = SubtitleParser.cue(at: player.currentTime().seconds, in: cues) {
                Text(cue.text)
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineSpacing(6)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
                    .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14))
                    .shadow(color: .black.opacity(0.85), radius: 8, y: 3)
                    .frame(maxWidth: 1500)
                    .padding(.horizontal, 80)
                    .padding(.bottom, 170)
            }
        }
        .allowsHitTesting(false)
    }
}
