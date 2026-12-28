// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// Slider over whole steps. It snaps to each one with a light tap and marks
/// the default. Drawn here because a system slider turns gray whenever the
/// browser window, whose changes the user is watching, is the key window.
struct TinkerSlider: View {
    private static let height: CGFloat = 24
    private static let trackHeight: CGFloat = 4
    private static let thumbDiameter: CGFloat = 16

    let title: String
    let value: Int
    let defaultValue: Int
    let range: ClosedRange<Int>
    var step = 1
    let valueText: String
    let onChange: (Int) -> Void

    @State private var isHovering = false
    @GestureState private var isDragging = false
    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let travel = max(proxy.size.width - Self.thumbDiameter, 1)
            let thumbX = Self.thumbDiameter / 2 + travel * fraction(value)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .frame(height: Self.trackHeight)
                Capsule()
                    .themedFill(.themeColor)
                    .frame(width: thumbX, height: Self.trackHeight)
                Capsule()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: 2, height: 10)
                    .position(x: Self.thumbDiameter / 2 + travel * fraction(defaultValue), y: Self.height / 2)
                Circle()
                    .fill(.white)
                    .overlay { Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5) }
                    .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                    .frame(width: Self.thumbDiameter, height: Self.thumbDiameter)
                    .scaleEffect(isDragging ? 1.18 : isHovering ? 1.08 : 1)
                    .background {
                        if isFocused {
                            Circle().inset(by: -3).themedFill(.themeColor).opacity(0.3)
                        }
                    }
                    .position(x: thumbX, y: Self.height / 2)
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.14), value: value)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isDragging)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, dragging, _ in dragging = true }
                    .onChanged { drag in
                        isFocused = true
                        let position = (drag.location.x - Self.thumbDiameter / 2) / travel
                        let span = CGFloat(range.upperBound - range.lowerBound)
                        change(to: range.lowerBound + Int((position * span / CGFloat(step)).rounded()) * step)
                    }
            )
        }
        .frame(height: Self.height)
        .onHover { isHovering = $0 }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { change(to: value - step); return .handled }
        .onKeyPress(.rightArrow) { change(to: value + step); return .handled }
        .accessibilityRepresentation {
            Slider(
                value: Binding(get: { Double(value) }, set: { change(to: Int($0.rounded())) }),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: Double(step)
            ) {
                Text(title)
            }
            .accessibilityValue(valueText)
        }
    }

    private func fraction(_ value: Int) -> CGFloat {
        CGFloat(value - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
    }

    private func change(to proposed: Int) {
        let newValue = min(max(proposed, range.lowerBound), range.upperBound)
        guard newValue != value else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(
            newValue == defaultValue ? .alignment : .levelChange, performanceTime: .drawCompleted)
        onChange(newValue)
    }
}
