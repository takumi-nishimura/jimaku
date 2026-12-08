import AppKit
import CoreGraphics
import Foundation

enum OverlayPresetPosition {
    case bottomCenter
    case topCenter
}

enum OverlayFontSizePreset: CaseIterable {
    case small
    case standard
    case large

    var title: String {
        switch self {
        case .small: return "小"
        case .standard: return "標準"
        case .large: return "大"
        }
    }

    var scale: Double {
        switch self {
        case .small: return 0.85
        case .standard: return 1.0
        case .large: return 1.2
        }
    }

    static func closest(to scale: Double) -> OverlayFontSizePreset {
        allCases.min(by: { abs($0.scale - scale) < abs($1.scale - scale) }) ?? .standard
    }
}

enum OverlayTextAlignment: String, Codable, CaseIterable {
    case center
    case left

    var title: String {
        switch self {
        case .center: return "中央"
        case .left: return "左"
        }
    }

    var appKitAlignment: NSTextAlignment {
        switch self {
        case .center: return .center
        case .left: return .left
        }
    }
}

struct ScreenPlacement: Codable, Equatable {
    var centerXRatio: Double
    var bottomYRatio: Double
    var width: Double
}

struct OverlaySettings: Codable, Equatable {
    static let minimumWidth: CGFloat = 360
    static let maximumWidthFraction: CGFloat = 0.95
    static let defaultMaxWidth: CGFloat = 1_000
    static let defaultWidthFraction: CGFloat = 0.86
    static let defaultEdgeInset: CGFloat = 32
    static let screenMargin: CGFloat = 8

    var placements: [String: ScreenPlacement] = [:]
    var showOriginal: Bool = true
    var fontScale: Double = OverlayFontSizePreset.standard.scale
    var lastScreenKey: String? = nil
    var textAlignment: OverlayTextAlignment = .center

    private enum CodingKeys: String, CodingKey {
        case placements, showOriginal, fontScale, lastScreenKey, textAlignment
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        placements = try values.decode([String: ScreenPlacement].self, forKey: .placements)
        showOriginal = try values.decode(Bool.self, forKey: .showOriginal)
        fontScale = try values.decode(Double.self, forKey: .fontScale)
        lastScreenKey = try values.decodeIfPresent(String.self, forKey: .lastScreenKey)
        textAlignment = try values.decodeIfPresent(OverlayTextAlignment.self, forKey: .textAlignment) ?? .center
    }

    static func resolveFileURL(stateDirectory: URL?) -> URL {
        let directory = stateDirectory ?? RuntimePaths.resolveStateDirectory()
        return directory.appendingPathComponent("overlay.json", isDirectory: false)
    }

    static func load(from url: URL) -> OverlaySettings {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(OverlaySettings.self, from: data) else {
            return OverlaySettings()
        }
        var sanitized = decoded
        if !sanitized.fontScale.isFinite || sanitized.fontScale <= 0 {
            sanitized.fontScale = OverlayFontSizePreset.standard.scale
        } else {
            sanitized.fontScale = min(max(sanitized.fontScale, 0.7), 1.6)
        }
        return sanitized
    }

    func save(to url: URL) {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(self)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal: keep overlay running even if persistence fails.
        }
    }

    @MainActor
    static func screenKey(for screen: NSScreen) -> String {
        if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let displayID = CGDirectDisplayID(number.uint32Value)
            if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
               let cfString = CFUUIDCreateString(nil, uuid) {
                return cfString as String
            }
        }
        return screen.localizedName
    }

    @MainActor
    static func screen(forKey key: String?, in screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        guard let key else { return nil }
        return screens.first { screenKey(for: $0) == key }
    }

    @MainActor
    static func screen(containing frame: NSRect, in screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        guard !screens.isEmpty else { return nil }
        let center = NSPoint(x: frame.midX, y: frame.midY)
        if let direct = screens.first(where: { $0.frame.contains(center) }) {
            return direct
        }
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for candidate in screens {
            let overlap = candidate.frame.intersection(frame)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestScreen = candidate
            }
        }
        if let bestScreen {
            return bestScreen
        }
        return screens.min { lhs, rhs in
            let dl = hypot(center.x - lhs.frame.midX, center.y - lhs.frame.midY)
            let dr = hypot(center.x - rhs.frame.midX, center.y - rhs.frame.midY)
            return dl < dr
        }
    }

    static func maxWidth(for visibleFrame: NSRect) -> CGFloat {
        max(minimumWidth, floor(visibleFrame.width * maximumWidthFraction))
    }

    static func clampedWidth(_ width: CGFloat, for visibleFrame: NSRect) -> CGFloat {
        let upper = maxWidth(for: visibleFrame)
        let candidate = width.isFinite ? width : defaultWidth(for: visibleFrame)
        return min(max(candidate, minimumWidth), upper)
    }

    static func defaultWidth(for visibleFrame: NSRect) -> CGFloat {
        clampedWidth(min(defaultMaxWidth, floor(visibleFrame.width * defaultWidthFraction)), for: visibleFrame)
    }

    static func defaultPlacement(
        for visibleFrame: NSRect,
        position: OverlayPresetPosition = .bottomCenter,
        height: CGFloat = 96
    ) -> ScreenPlacement {
        let width = Double(defaultWidth(for: visibleFrame))
        let safeHeight = max(1, visibleFrame.height)
        let bottomRatio: Double
        switch position {
        case .bottomCenter:
            bottomRatio = clampRatio(Double(defaultEdgeInset / safeHeight))
        case .topCenter:
            let desiredY = max(0, visibleFrame.height - height - defaultEdgeInset)
            bottomRatio = clampRatio(Double(desiredY / safeHeight))
        }
        return ScreenPlacement(centerXRatio: 0.5, bottomYRatio: bottomRatio, width: width)
    }

    static func frame(for placement: ScreenPlacement, height: CGFloat, in visibleFrame: NSRect) -> NSRect {
        let width = clampedWidth(CGFloat(placement.width), for: visibleFrame)
        let maxHeight = max(60, visibleFrame.height - screenMargin * 2)
        let clampedHeight = min(max(48, height), maxHeight)

        let centerRatio = CGFloat(clampRatio(placement.centerXRatio))
        let bottomRatio = CGFloat(clampRatio(placement.bottomYRatio))

        let desiredX = visibleFrame.minX + visibleFrame.width * centerRatio - width / 2
        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - width)
        let originX = min(max(desiredX, minX), maxX)

        let desiredY = visibleFrame.minY + visibleFrame.height * bottomRatio
        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - clampedHeight)
        let originY = min(max(desiredY, minY), maxY)

        return NSRect(
            x: round(originX),
            y: round(originY),
            width: round(width),
            height: round(clampedHeight)
        )
    }

    static func placement(from frame: NSRect, in visibleFrame: NSRect) -> ScreenPlacement {
        let width = clampedWidth(frame.width, for: visibleFrame)
        let safeWidth = max(1, visibleFrame.width)
        let safeHeight = max(1, visibleFrame.height)
        let centerRatio = clampRatio(Double((frame.midX - visibleFrame.minX) / safeWidth))
        let bottomRatio = clampRatio(Double((frame.minY - visibleFrame.minY) / safeHeight))
        return ScreenPlacement(
            centerXRatio: centerRatio,
            bottomYRatio: bottomRatio,
            width: Double(width)
        )
    }

    private static func clampRatio(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(max(value, 0), 1)
    }
}
