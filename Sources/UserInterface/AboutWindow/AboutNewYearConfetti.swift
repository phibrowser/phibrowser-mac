// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI

enum AboutNewYear {
    /// December 27, once the Santa hat is gone, through January 7: dragging the conch fires confetti.
    static func isCelebrating(on date: Date, timeZone: TimeZone = .current) -> Bool {
        let (month, day) = monthAndDay(of: date, timeZone: timeZone)
        return (month == 12 && day >= 27) || (month == 1 && day <= 7)
    }

    static func hasYearTurned(on date: Date, timeZone: TimeZone = .current) -> Bool {
        let (month, day) = monthAndDay(of: date, timeZone: timeZone)
        return month == 1 && day <= 7
    }

    private static func monthAndDay(of date: Date, timeZone: TimeZone) -> (month: Int, day: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return (calendar.component(.month, from: date), calendar.component(.day, from: date))
    }
}

/// One shot from the conch. Each piece's position depends only on the time since launch.
struct ConfettiBurst: Identifiable {
    static let lifetime: TimeInterval = 4

    let id = UUID()
    let start = Date()
    let pieces: [Piece]

    /// - Parameters:
    ///   - power: 0...1, how far the conch was pulled.
    ///   - aim: -1...1, leftmost to rightmost.
    init(power: Double, aim: Double) {
        let power = min(max(power, 0), 1)
        let angle = -80 + 26 * min(max(aim, -1), 1)
        pieces = (0..<Int(8 + 112 * power * power)).map { _ in
            Piece(power: power, angle: .degrees(angle + .random(in: -34...34)))
        }
    }

    struct Piece {
        enum Shape {
            case paper, dot, streamer
        }

        private static let colors: [Color] = [
            Color(red: 0.98, green: 0.75, blue: 0.24),
            Color(red: 0.96, green: 0.34, blue: 0.37),
            Color(red: 0.31, green: 0.56, blue: 0.97),
            Color(red: 0.24, green: 0.79, blue: 0.63),
            Color(red: 0.64, green: 0.45, blue: 0.96)
        ]
        private static let drag = 2.4

        let shape: Shape
        let color: Color
        private let velocity: CGVector
        private let fallSpeed = Double.random(in: 75...130)
        private let sway = Double.random(in: 3...9)
        private let phase = Double.random(in: 0...(2 * .pi))
        private let spin = Double.random(in: -4...4)
        private let flutter = Double.random(in: 5...11)
        private let size = Double.random(in: 4.5...7)

        init(power: Double, angle: Angle) {
            let roll = Double.random(in: 0...1)
            shape = roll < 0.65 ? .paper : roll < 0.88 ? .dot : .streamer
            color = Self.colors.randomElement() ?? .yellow
            let speed = (180 + 520 * power) * Double.random(in: 0.35...1)
            velocity = CGVector(dx: cos(angle.radians) * speed, dy: sin(angle.radians) * speed)
        }

        func offset(at time: Double) -> CGSize {
            let travelled = (1 - exp(-Self.drag * time)) / Self.drag
            let swayAmount = sway * min(time, 1) * sin(time * 3 + phase)
            return CGSize(
                width: velocity.dx * travelled + swayAmount,
                height: velocity.dy * travelled + fallSpeed * (time - travelled)
            )
        }

        func draw(in context: GraphicsContext, origin: CGPoint, time: Double) {
            var context = context
            let offset = offset(at: time)
            context.translateBy(x: origin.x + offset.width, y: origin.y + offset.height)
            context.rotate(by: .radians(phase + spin * time))
            context.opacity = min(1, (ConfettiBurst.lifetime - time) / 0.7)

            switch shape {
            case .paper:
                // Squashing one axis reads as the paper tumbling in 3D.
                let height = size * 1.5 * max(0.15, abs(cos(flutter * time + phase)))
                context.fill(
                    Path(CGRect(x: -size / 2, y: -height / 2, width: size, height: height)),
                    with: .color(color)
                )
            case .dot:
                let diameter = size * 0.75
                context.fill(
                    Path(ellipseIn: CGRect(x: -diameter / 2, y: -diameter / 2, width: diameter, height: diameter)),
                    with: .color(color)
                )
            case .streamer:
                var path = Path()
                path.move(to: CGPoint(x: -9, y: 0))
                for x in stride(from: -8.0, through: 9, by: 1) {
                    path.addLine(to: CGPoint(x: x, y: 2.5 * sin(x * 0.8 + flutter * time)))
                }
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
        }
    }
}

struct AboutConfettiView: View {
    let bursts: [ConfettiBurst]
    let origin: CGPoint

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, _ in
                for burst in bursts {
                    let time = timeline.date.timeIntervalSince(burst.start)
                    guard time >= 0, time < ConfettiBurst.lifetime else { continue }
                    for piece in burst.pieces {
                        piece.draw(in: context, origin: origin, time: time)
                    }
                }
            }
        }
    }
}

/// Text whose year rolls like an odometer, moving only the digits that change.
struct AboutRollingYearText: View {
    let text: String
    let oldYear: Int
    let newYear: Int
    /// 0 shows the old year, 1 the new one.
    let progress: Double

    var body: some View {
        if let range = text.range(of: String(newYear)) {
            HStack(spacing: 0) {
                Text(text[..<range.lowerBound])
                HStack(spacing: 0) {
                    ForEach(Array(zip(String(oldYear), String(newYear)).enumerated()), id: \.offset) { _, digits in
                        digit(from: digits.0, to: digits.1)
                    }
                }
                .environment(\.layoutDirection, .leftToRight)
                Text(text[range.upperBound...])
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(text))
        } else {
            Text(text)
        }
    }

    @ViewBuilder private func digit(from old: Character, to new: Character) -> some View {
        if old == new {
            Text(String(new))
        } else {
            Text(String(new))
                .hidden()
                .overlay {
                    GeometryReader { proxy in
                        let height = proxy.size.height
                        ZStack {
                            Text(String(old)).offset(y: -height * progress)
                            Text(String(new)).offset(y: height * (1 - progress))
                        }
                        .fixedSize()
                        .frame(width: proxy.size.width, height: height)
                    }
                }
                .clipped()
        }
    }
}
