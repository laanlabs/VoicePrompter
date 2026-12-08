//
//  AppSettings.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import SwiftUI
import Combine

enum ScrollMode: String, CaseIterable {
    case voiceTrack = "Voice Track"
    case fixedSpeed = "Fixed Speed"
    case manual = "Manual"

    /// The raw values are what is stored, so they stay in English; this is what is shown.
    var title: LocalizedStringResource {
        switch self {
        case .voiceTrack: "Voice Track"
        case .fixedSpeed: "Fixed Speed"
        case .manual: "Manual"
        }
    }
}

enum TrackingMode: String, CaseIterable {
    case strict = "Strict"
    case mix = "Mix"
    case loose = "Loose"

    var title: LocalizedStringResource {
        switch self {
        case .strict: "Strict"
        case .mix: "Mix"
        case .loose: "Loose"
        }
    }

    var description: LocalizedStringResource {
        switch self {
        case .strict: "Precise word-by-word tracking"
        case .mix: "Balanced tracking (default)"
        case .loose: "Flexible, allows improvisation"
        }
    }
}

class AppSettings: ObservableObject {
    /// One instance for the whole app, so a change made in Settings reaches a
    /// teleprompter that is already on screen (on the Mac they are separate windows).
    static let shared = AppSettings()

    @AppStorage("fontSize") var fontSize: Double = 32
    @AppStorage("textColor") var textColorData: Data = try! JSONEncoder().encode(CodableColor.white)
    @AppStorage("backgroundColor") var backgroundColorData: Data = try! JSONEncoder().encode(CodableColor.black)
    @AppStorage("lineSpacing") var lineSpacing: Double = 1.4
    @AppStorage("horizontalMargin") var horizontalMargin: Double = 40
    @AppStorage("highlightCurrentLine") var highlightCurrentLine: Bool = true
    @AppStorage("mirrorMode") var mirrorMode: Bool = false
    @AppStorage("scrollMode") var scrollModeRaw: String = ScrollMode.voiceTrack.rawValue
    @AppStorage("fixedScrollSpeed") var fixedScrollSpeed: Double = 2.0
    @AppStorage("showMicLevel") var showMicLevel: Bool = true
    @AppStorage("micBoost") var micBoost: Double = 1.0  // 1.0 to 4.0x gain
    @AppStorage("voiceIsolation") var voiceIsolation: Bool = false
    @AppStorage("trackingMode") var trackingModeRaw: String = TrackingMode.mix.rawValue
    /// The language VoiceTrack listens for: a `ScriptLanguage` code, or
    /// `ScriptLanguage.automatic` to go by what each script is written in.
    @AppStorage("scriptLanguage") var scriptLanguage: String = ScriptLanguage.automatic
    // Recording. Whether the live camera picture is shown while presenting;
    // recording works either way. Off, the script sits on the background colour.
    @AppStorage("showCameraBehindText") var showCamera: Bool = false
    /// Shown as a small window in the corner instead of behind the script.
    @AppStorage("cameraMinimized") var cameraMinimized: Bool = false
    /// Where the small window was dragged to, from 0 to 1 across and down the
    /// room it has to move in. It starts at the bottom left.
    @AppStorage("cameraWindowX") var cameraWindowX: Double = 0
    @AppStorage("cameraWindowY") var cameraWindowY: Double = 1
    /// How strongly the background colour is laid over the camera picture, to keep the script readable.
    @AppStorage("cameraDimming") var cameraDimming: Double = 0.45
    /// Empty means the system's default camera.
    @AppStorage("cameraID") var cameraID: String = ""

    var trackingMode: TrackingMode {
        get { TrackingMode(rawValue: trackingModeRaw) ?? .mix }
        set { trackingModeRaw = newValue.rawValue }
    }

    var textColor: Color {
        get { CodableColor.decode(textColorData)?.color ?? .white }
        set { textColorData = (try? JSONEncoder().encode(CodableColor(newValue))) ?? textColorData }
    }

    var backgroundColor: Color {
        get { CodableColor.decode(backgroundColorData)?.color ?? .black }
        set { backgroundColorData = (try? JSONEncoder().encode(CodableColor(newValue))) ?? backgroundColorData }
    }

    /// Colour for the controls drawn over the script. The background is user
    /// chosen, so white controls would vanish on a light one.
    var chromeColor: Color {
        (CodableColor.decode(backgroundColorData) ?? .black).isLight ? .black : .white
    }

    var scrollMode: ScrollMode {
        get {
            ScrollMode(rawValue: scrollModeRaw) ?? .voiceTrack
        }
        set {
            scrollModeRaw = newValue.rawValue
        }
    }
}

// Custom Codable wrapper for Color
struct CodableColor: Codable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    var color: Color {
        Color(red: red, green: green, blue: blue, opacity: alpha)
    }

    /// Relative luminance above the point where black reads better than white.
    var isLight: Bool {
        0.2126 * red + 0.7152 * green + 0.0722 * blue > 0.6
    }

    init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// sRGB components, resolved the same way on iOS and macOS.
    init(_ color: Color) {
        let resolved = color.resolve(in: EnvironmentValues())
        self.init(red: Double(resolved.red), green: Double(resolved.green),
                  blue: Double(resolved.blue), alpha: Double(resolved.opacity))
    }

    static func decode(_ data: Data) -> CodableColor? {
        try? JSONDecoder().decode(CodableColor.self, from: data)
    }

    static let white = CodableColor(red: 1, green: 1, blue: 1)
    static let black = CodableColor(red: 0, green: 0, blue: 0)
}
