import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// A single frame of the hand-drawn scramble sheet.
struct ScrambleFrame: View {
    static let restingFrame = 110
    let sheet: Image
    let ink: Color
    let side: CGFloat
    let frame: Int

    var body: some View {
        ink.mask {
            sheet
                .resizable()
                .interpolation(.high)
                .frame(width: side * 15, height: side * 15)
                .offset(x: -CGFloat(frame % 15) * side, y: -CGFloat(frame / 15) * side)
                .frame(width: side, height: side, alignment: .topLeading)
                .clipped()
                .luminanceToAlpha()
                .environment(\.layoutDirection, .leftToRight)
        }
        .frame(width: side, height: side)
    }
}

/// A 7.5-second loop sampled at 30 fps. Only the monochrome stroke is stored.
struct BrainMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let side: CGFloat
    var animated = false
    var ink: Color = .primary
    var cycle: TimeInterval = 7.5

    var body: some View {
        let moving = animated && !reduceMotion && scenePhase == .active
        TimelineView(.animation(minimumInterval: cycle / 225, paused: !moving)) { context in
            let elapsed = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: cycle)
            let frame = moving ? Int(elapsed * 225 / cycle) : ScrambleFrame.restingFrame
            ScrambleFrame(sheet: Image("Scramble"), ink: ink, side: side, frame: frame)
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

struct BrainProgressStyle: ProgressViewStyle {
    @Environment(\.controlSize) private var size

    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 10) {
            BrainMark(side: size == .small ? 16 : size == .large ? 54 : 26, animated: true)
            configuration.label
        }
    }
}

nonisolated struct PencilDrawing: View, Animatable {
    let strokes: [Path]
    let ink: Color
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            // Budget by distance, with a short minimum for dots and pen lifts.
            let lengths = strokes.map { path -> CGFloat in
                var previous = CGPoint.zero
                var length: CGFloat = 0
                path.forEach { element in
                    switch element {
                    case let .move(to: p): previous = p
                    case let .line(to: p):
                        length += hypot(p.x - previous.x, p.y - previous.y)
                        previous = p
                    default: break
                    }
                }
                return max(5, length)
            }
            var remaining = lengths.reduce(0, +) * progress
            for (path, length) in zip(strokes, lengths) {
                guard remaining > 0 else { break }
                let stroke = remaining >= length ? path : path.trimmedPath(from: 0, to: remaining / length)
                context.stroke(stroke, with: .color(ink.opacity(0.86)),
                               style: StrokeStyle(lineWidth: 2.45, lineCap: .round, lineJoin: .round))
                var echo = context
                echo.translateBy(x: 0.6, y: -0.5)
                echo.rotate(by: .degrees(1.7))
                echo.stroke(stroke, with: .color(ink.opacity(0.38)),
                            style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                remaining -= length
            }
        }
    }
}

enum PencilStrokes {
    static func line(_ points: (Double, Double)...) -> Path {
        var path = Path()
        let origin = points[0]
        path.move(to: CGPoint(x: origin.0, y: origin.1))
        for (a, b) in zip(points, points.dropFirst()) {
            let count = max(1, Int(hypot(b.0 - a.0, b.1 - a.1) * 2))
            for i in 1...count {
                let t = Double(i) / Double(count)
                let x = a.0 + (b.0 - a.0) * t
                let y = a.1 + (b.1 - a.1) * t
                path.addLine(to: CGPoint(x: x + 0.15 * sin(y * 4.7), y: y + 0.16 * cos(x * 5.3)))
            }
        }
        return path
    }

    static func loop(_ x: Double, _ y: Double, _ radius: Double, sweep: Double = 6.46) -> Path {
        var path = Path()
        for i in 0...64 {
            let angle = -2.35 + sweep * Double(i) / 64
            let r = radius * (1 + 0.035 * sin(3 * angle) + 0.017 * cos(13 * angle))
            let p = CGPoint(x: x + r * cos(angle), y: y + r * sin(angle))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
}

enum InkwellGlyphKind {
    case lock, globe, folder, plus, external, warning, clock, account, check, copy, key, offline, sync

    var strokes: [Path] {
        switch self {
        case .lock:
            return [
                PencilStrokes.line((8.5, 14), (23.5, 13.5), (24, 26), (8, 26.5), (8.5, 14)),
                PencilStrokes.line((11, 13.5), (11, 9.5), (13, 6), (17, 4.8), (21, 8), (21, 13.5)),
                PencilStrokes.line((16, 17.5), (15.8, 20.5)),
            ]
        case .globe:
            return [
                PencilStrokes.loop(16, 16, 11),
                PencilStrokes.line((5, 16), (27, 16)),
                PencilStrokes.line((16, 5), (13, 10), (13, 22), (16, 27)),
                PencilStrokes.line((16, 5), (19, 10), (19, 22), (16, 27)),
            ]
        case .folder:
            return [
                PencilStrokes.line((4, 10), (12, 9.5), (14.5, 12), (28, 12), (27, 25.5), (5, 26), (4, 10)),
                PencilStrokes.line((4.5, 15), (27, 15)),
            ]
        case .plus:
            return [
                PencilStrokes.loop(16, 16, 11),
                PencilStrokes.line((16, 10), (16, 22)),
                PencilStrokes.line((10, 16), (22, 16)),
            ]
        case .external:
            return [
                PencilStrokes.line((7, 9), (14, 9)),
                PencilStrokes.line((7, 9), (7, 25), (23, 25), (23, 17)),
                PencilStrokes.line((15, 13), (25, 5)),
                PencilStrokes.line((18, 5), (25, 5), (25, 12)),
            ]
        case .warning:
            return [
                PencilStrokes.line((3, 26), (16, 4), (29, 26), (3, 26)),
                PencilStrokes.line((16.5, 10), (16, 17.5)),
                PencilStrokes.line((15.7, 22), (16.1, 22)),
            ]
        case .clock:
            return [
                PencilStrokes.loop(16, 16, 11),
                PencilStrokes.line((16, 10), (16, 16), (20, 19)),
            ]
        case .sync:
            return [
                PencilStrokes.loop(16, 16, 11, sweep: 5.55),
                PencilStrokes.line((7, 3), (7, 10), (13, 9)),
            ]
        case .account:
            return [
                PencilStrokes.loop(13, 10, 5),
                PencilStrokes.line((4, 25), (6, 20), (11, 18), (16, 18), (19, 20), (21, 25)),
            ]
        case .check:
            return [
                PencilStrokes.line((5, 16), (9, 20), (12, 24), (18, 16), (23, 10), (28, 6)),
                PencilStrokes.line((12, 23), (17, 17), (25, 8)),
            ]
        case .copy:
            return [
                PencilStrokes.line((10, 8), (22, 8), (23, 21), (11, 22), (10, 8)),
                PencilStrokes.line((8, 11), (8, 24), (20, 24)),
            ]
        case .key:
            return [
                PencilStrokes.loop(10, 16, 4),
                PencilStrokes.line((14, 16), (25, 16)),
                PencilStrokes.line((21, 16), (21, 19)),
                PencilStrokes.line((25, 16), (25, 20)),
            ]
        case .offline:
            return [
                PencilStrokes.line((5, 5), (15, 16), (27, 27)),
                PencilStrokes.line((3, 12), (7, 9)),
                PencilStrokes.line((13, 7), (19, 7), (24, 9), (29, 12)),
                PencilStrokes.line((7, 17), (11, 14)),
                PencilStrokes.line((19, 13), (24, 16)),
                PencilStrokes.line((12, 21), (16, 19)),
                PencilStrokes.line((16, 25), (16.3, 25)),
            ]
        }
    }
}

struct InkwellGlyph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var complete = false
    let kind: InkwellGlyphKind
    var side: CGFloat = 24
    var ink: Color = .primary
    var animated = false

    init(_ kind: InkwellGlyphKind, side: CGFloat = 24, ink: Color = .primary, animated: Bool = false) {
        self.kind = kind
        self.side = side
        self.ink = ink
        self.animated = animated
    }

    var body: some View {
        PencilDrawing(strokes: kind.strokes, ink: ink, progress: complete || reduceMotion || !animated ? 1 : 0)
            .frame(width: side, height: side)
            .accessibilityHidden(true)
            .onAppear {
                guard animated, !reduceMotion else { return }
                withAnimation(.timingCurve(0.28, 0.07, 0.62, 1, duration: 0.72)) {
                    complete = true
                }
            }
    }
}

enum InkwellTypography {
    static func wordmark(size: CGFloat) -> Font {
        #if canImport(UIKit)
        if UIFont(name: "LibreCaslonText-Regular", size: size) != nil {
            return .custom("LibreCaslonText-Regular", size: size)
        }
        #elseif canImport(AppKit)
        if NSFont(name: "LibreCaslonText-Regular", size: size) != nil {
            return .custom("LibreCaslonText-Regular", size: size)
        }
        #endif
        return .system(size: size, design: .serif)
    }
}
