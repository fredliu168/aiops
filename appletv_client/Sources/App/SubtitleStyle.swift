import SwiftUI

/// Subtitle appearance presets owned by PlayerScreen via `@AppStorage`
/// (`cinema.subtitleSize`, `cinema.subtitleColor`, `cinema.subtitlePosition`).
enum SubtitleSizeOption: String, CaseIterable, Identifiable, Sendable {
    case small
    case standard
    case large
    case extraLarge

    var id: String { rawValue }

    var title: String {
        switch self {
        case .small: return "小"
        case .standard: return "标准"
        case .large: return "大"
        case .extraLarge: return "特大"
        }
    }

    /// Point size persisted as a Double in `cinema.subtitleSize`.
    var fontSize: Double {
        switch self {
        case .small: return 30
        case .standard: return 38
        case .large: return 48
        case .extraLarge: return 62
        }
    }

    /// Resolves a persisted point size to the nearest known preset.
    static func resolve(_ pointSize: Double) -> SubtitleSizeOption {
        guard pointSize.isFinite, pointSize > 0 else { return .standard }
        return allCases.min {
            abs($0.fontSize - pointSize) < abs($1.fontSize - pointSize)
        } ?? .standard
    }
}

enum SubtitleColorOption: String, CaseIterable, Identifiable, Sendable {
    case white
    case yellow
    case cyan
    case green
    case orange

    var id: String { rawValue }

    var title: String {
        switch self {
        case .white: return "白"
        case .yellow: return "黄"
        case .cyan: return "青"
        case .green: return "绿"
        case .orange: return "橙"
        }
    }

    var color: Color {
        switch self {
        case .white: return .white
        case .yellow: return .yellow
        case .cyan: return .cyan
        case .green: return .green
        case .orange: return .orange
        }
    }

    static func resolve(_ raw: String) -> SubtitleColorOption {
        SubtitleColorOption(rawValue: raw) ?? .white
    }
}

enum SubtitlePositionOption: String, CaseIterable, Identifiable, Sendable {
    case low
    case medium
    case high
    case top

    var id: String { rawValue }

    var title: String {
        switch self {
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .top: return "顶部"
        }
    }

    /// Bottom safe distance for the self-drawn subtitle layer.
    var bottomPadding: CGFloat {
        switch self {
        case .low: return 110
        case .medium: return 170
        case .high: return 240
        case .top: return 320
        }
    }

    static func resolve(_ raw: String) -> SubtitlePositionOption {
        SubtitlePositionOption(rawValue: raw) ?? .low
    }
}
