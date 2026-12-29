import SwiftUI

/// Every colour, size, font and duration of the interface. Change the look here, not in the screens.
enum Theme {
    static let ink = color(0xf6f4f1), dim = color(0xc0bfc3), hot = color(0xff5b45), onHot = color(0x1d0a06)
    static let window = color(0x17181d), veil = color(0x121318, 0.66), overlay = color(0x121318, 0.72), viewer = color(0x0c0d11, 0.86)
    static let glass = color(0x262830, 0.72), line = Color.white.opacity(0.13), bar = color(0x0c0d11, 0.5), picker = color(0x0c0d11, 0.45)
    static let paper = color(0xf6f4f1), onPaper = color(0x17181d), undo = color(0xc02c18), still = color(0xa9a8ae), placeholder = color(0xb9b8be)
    static let tile = color(0x2a2c34), shade = color(0x15161b), screen = color(0x0b0d11), emptyCard = color(0x3a3c44)
    static let cross = color(0x14151a, 0.78), romance = color(0xff965a), story = color(0xf4efe6)

    static let title = Font.system(size: 15, weight: .semibold), text = Font.system(size: 15), strong = Font.system(size: 15, weight: .semibold)
    static let input = Font.system(size: 16), small = Font.system(size: 14), badge = Font.system(size: 13, weight: .semibold)
    static let lead = Font.system(size: 17), button = Font.system(size: 16, weight: .semibold), drop = Font.system(size: 32, weight: .bold)
    static let mark = Font.system(size: 9), legal = Font.system(size: 12, design: .monospaced), toastText = Font.system(size: 15, weight: .medium), toastAction = Font.system(size: 15, weight: .bold)

    /// The line height of text that runs over several lines, in parts of its size.
    static let lines = AttributedString.LineHeight.multiple(factor: 1.4)

    static let header = 52.0, lights = 92.0, status = 38.0, content = 900.0
    static let strip = 52.0, wave = 22.0, action = 44.0
    /// A window up to this width puts the chat under the screen.
    static let narrow = 700.0
    static let gap = 8.0, words = 10.0, edge = 16.0, movieGap = 14.0, chatGap = 12.0, boxGap = 10.0
    static let gridPadding = EdgeInsets(top: 4, leading: 16, bottom: 16, trailing: 12)
    static let inputPadding = EdgeInsets(top: 16, leading: 10, bottom: 13, trailing: 10)
    /// The mark at the end of the chat adds one more `gap` below.
    static let chatPadding = EdgeInsets(top: 16, leading: 14, bottom: 0, trailing: 14)
    static let moviePadding = EdgeInsets(top: 4, leading: 20, bottom: 14, trailing: 20), moviePaddingNarrow = EdgeInsets(top: 4, leading: 12, bottom: 8, trailing: 12)
    enum Radius { static let slot = 4.0, strip = 7.0, tile = 10.0, card = 12.0, screen = 14.0, movie = 16.0, bubble = 18.0, box = 20.0, chat = 22.0 }

    static func chat(_ width: Double) -> Double { min(370, max(300, width * 0.3)) }
    /// The mockup measures heights with the desk under the window.
    static func page(_ height: Double) -> Double { height + 108 }
    static func tileHeight(_ height: Double) -> Double { height < 540 ? 96 : min(150, max(92, page(height) * 0.17)) }
    static func headline(_ width: Double) -> Font { .system(size: min(44, max(28, width * 0.044)), weight: .bold) }

    static func ease(_ seconds: Double) -> Animation { .timingCurve(0.2, 0.85, 0.25, 1, duration: seconds) }
    static let fade = Animation.easeInOut(duration: 0.35), ambient = Animation.easeInOut(duration: 1.2), hover = Animation.easeInOut(duration: 0.2)
    static let move = ease(0.55), shift = ease(0.42), bubble = ease(0.38), grow = ease(0.7), collapse = ease(0.6), look = Animation.easeInOut(duration: 0.7)
    static let toast = ease(0.35), rise = ease(0.32), touch = ease(0.3), press = ease(0.2), zoom = ease(0.5), pop = Animation.easeInOut(duration: 0.14)
    static let light = Animation.easeInOut(duration: 0.9), glance = Animation.easeInOut(duration: 0.15), sweep = Animation.easeOut(duration: 0.75), barFade = Animation.easeInOut(duration: 0.5)
    static let flightSeconds = 0.62, flight = Animation.timingCurve(0.55, 0, 0.15, 1, duration: flightSeconds)
    static func steady(_ seconds: Double) -> Animation { .linear(duration: seconds) }
    static func creep(_ seconds: Double) -> Animation { .easeOut(duration: seconds) }

    static func color(_ hex: UInt32, _ opacity: Double = 1) -> Color {
        Color(.sRGB, red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, opacity: opacity)
    }
}
