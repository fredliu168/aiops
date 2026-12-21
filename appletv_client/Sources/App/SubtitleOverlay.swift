import AVFoundation
import SwiftUI

/// AVPlayer has no easy way to attach a standalone WebVTT file to a direct or
/// transcoded movie, so draw the active cue above the video and read the
/// active decoder's clock directly. It never receives focus, keeping the system
/// transport controls usable. The same layer is used for external/online
/// subtitles in local (VLC) playback.
struct SubtitleOverlay: View {
    let clock: () -> Double
    let cues: [SubtitleCue]
    var size: SubtitleSizeOption = .standard
    var color: SubtitleColorOption = .white
    /// `.medium` keeps the original 170pt bottom inset for callers that do not
    /// pass the user's persisted position.
    var position: SubtitlePositionOption = .medium
    /// Positive values make subtitles appear later.
    var delay: Double = 0
    /// Extra inset for the local player's transport bar while controls show.
    var extraBottom: CGFloat = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            if let cue = SubtitleParser.cue(at: clock() - delay, in: cues) {
                Text(cue.text)
                    .font(.system(size: size.fontSize, weight: .semibold))
                    .foregroundStyle(color.color)
                    .multilineTextAlignment(.center)
                    .lineSpacing(6)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
                    .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14))
                    .shadow(color: .black.opacity(0.85), radius: 8, y: 3)
                    .frame(maxWidth: 1500)
                    .padding(.horizontal, 80)
                    .padding(.bottom, position.bottomPadding + extraBottom)
            }
        }
        .allowsHitTesting(false)
    }
}
