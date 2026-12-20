import Foundation
import AVFoundation

/// Times are seconds. Only exact chapter titles or explicit markers are trusted.
/// Remember what was skipped for the lifetime of this showing so a rewind works.
struct SkipMarkers: Codable, Hashable, Sendable {
    var introStart: Double?
    var introEnd: Double?
    var creditsStart: Double?
    var creditsEnd: Double?

    var validated: Self {
        func seconds(_ value: Double?) -> Double? {
            guard let value, value.isFinite, value >= 0 else { return nil }
            return value
        }
        return Self(introStart: seconds(introStart), introEnd: seconds(introEnd),
                    creditsStart: seconds(creditsStart), creditsEnd: seconds(creditsEnd))
    }

    mutating func addChapter(_ title: String, start: Double, end: Double) {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return }
        switch title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "intro", "opening", "opening credits", "opening titles", "op", "片头", "片头曲", "片頭", "片頭曲":
            guard introEnd == nil else { return }
            introStart = start
            introEnd = end
        case "credits", "end credits", "closing credits", "ending credits", "ed", "片尾", "片尾曲", "片尾字幕":
            guard creditsStart == nil else { return }
            creditsStart = start
            creditsEnd = end
        default: break
        }
    }

    mutating func merge(_ chapters: Self) {
        if introEnd == nil { introStart = chapters.introStart; introEnd = chapters.introEnd }
        if creditsStart == nil { creditsStart = chapters.creditsStart; creditsEnd = chapters.creditsEnd }
    }

    static func read(from asset: AVAsset) async -> SkipMarkers {
        var result = Self()
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages) else {
            return result
        }
        for group in groups {
            for item in group.items where item.commonKey == .commonKeyTitle {
                if let title = try? await item.load(.stringValue) {
                    result.addChapter(title, start: group.timeRange.start.seconds, end: group.timeRange.end.seconds)
                }
            }
        }
        return result
    }
}

struct SkipSession {
    var markers: SkipMarkers
    private var skippedIntro = false
    private var skippedCredits = false

    init(_ markers: SkipMarkers = SkipMarkers()) { self.markers = markers }

    mutating func destination(at time: Double, duration: Double) -> Double? {
        guard duration.isFinite, duration > 0, time >= 0, time < duration else { return nil }
        let start = markers.introStart ?? 0
        if !skippedIntro, let end = markers.introEnd, start >= 0, start <= time, time < end,
           end < duration, end <= (markers.creditsStart ?? duration) {
            skippedIntro = true
            return end
        }
        let end = markers.creditsEnd ?? duration
        if !skippedCredits, let start = markers.creditsStart, start > 0, start <= time, time < end,
           end <= duration + 0.5 {
            skippedCredits = true
            return min(end, duration)
        }
        return nil
    }
}
