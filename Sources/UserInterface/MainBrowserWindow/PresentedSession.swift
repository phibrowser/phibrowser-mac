// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation

/// The Space session a window's shared chrome shows.
///
/// Chrome that belongs to the window (a sidebar's header, Spaces strip and
/// bottom bar) takes this instead of a `BrowserState` and follows the window
/// to whichever Space it presents. Content that belongs to one Space (its
/// pinned tabs, its tab list, its pages) keeps its own `BrowserState`.
@MainActor
final class PresentedSession {
    private let subject: CurrentValueSubject<BrowserState, Never>
    private let followsTheme: Bool

    /// The theme the chrome draws in. Chrome binds to it once: in a window
    /// that presents several Spaces it follows the presented one's.
    let themeContext: BrowserThemeContext

    /// A window that only ever shows `state`.
    init(fixed state: BrowserState) {
        subject = CurrentValueSubject(state)
        themeContext = state.themeContext
        followsTheme = false
    }

    /// A window that presents its Spaces in turn, starting with `state`.
    init(presenting state: BrowserState) {
        subject = CurrentValueSubject(state)
        themeContext = BrowserThemeContext(following: state.themeContext)
        followsTheme = true
    }

    var state: BrowserState { subject.value }

    /// The presented state, the current one first. `state` already answers
    /// with the new one when a value is delivered.
    var statePublisher: AnyPublisher<BrowserState, Never> {
        subject.removeDuplicates { $0 === $1 }.eraseToAnyPublisher()
    }

    func present(_ state: BrowserState) {
        guard state !== subject.value else { return }
        if followsTheme {
            themeContext.follow(state.themeContext)
        }
        subject.send(state)
    }

    /// A publisher of the presented state, re-subscribed to each state the
    /// window presents: its current value is delivered on every switch.
    func publisher<P: Publisher>(
        _ select: @escaping (BrowserState) -> P
    ) -> AnyPublisher<P.Output, Never> where P.Failure == Never {
        statePublisher.map(select).switchToLatest().eraseToAnyPublisher()
    }
}
