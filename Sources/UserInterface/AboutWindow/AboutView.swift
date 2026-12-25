// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import AppKit

struct AboutView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("aboutLastCelebratedYear") private var lastCelebratedYear = 0
    @State private var currentDate = Date()
    /// Set once this window rolls the copyright year over.
    @State private var yearBeforeRoll: Int?
    @State private var yearRoll = 0.0
    @State private var showsEnlargedCopyright = false
    @State private var emphasizesYear = false
    @State private var bursts: [ConfettiBurst] = []
    @State private var shotCount = 0
    private let now: () -> Date
    static let contentSize = NSSize(width: 290, height: 392)

    private let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ??
                         Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Phi"

    private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"

    private let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"

    private static let chromiumInfoKey = "Chromium version"
    private static let frameworkShortVersionKey = "CFBundleShortVersionString"

    /// Chromium project home — linked from the first 'Chromium' in acknowledgements.
    private static let chromiumProjectURL = URL(string: "https://www.chromium.org/Home/")!
    /// Chromium source tree — linked from 'open source software' after 'Chromium's'.
    private static let chromiumSourceURL = URL(string: "chrome://credits")!
    /// Third-party credits page shipped with the app (`Resources/credits.html`, Copy Bundle Resources).
    private static let phiCreditsURL: URL = {
        guard let url = Bundle.main.url(forResource: "credits", withExtension: "html") else {
            assertionFailure("About: credits.html missing from app bundle (Copy Bundle Resources)")
            return URL(string: "https://www.chromium.org/developers/credits/")!
        }
        return url
    }()

    /// Shared by all text below the app name.
    private static let detailFontSize: CGFloat = 10
    private static let acknowledgementsLayoutWidth: CGFloat = 250
    private static let chromiumProjectLinkMarker = "__PHI_CHROMIUM_PROJECT_LINK__"
    private static let chromiumSourceLinkMarker = "__PHI_CHROMIUM_SOURCE_LINK__"
    private static let otherOpenSourceLinkMarker = "__PHI_OTHER_OPEN_SOURCE_LINK__"

    init(now: @escaping () -> Date = { Date() }) {
        self.now = now
    }

    private var currentYear: Int {
        Calendar.current.component(.year, from: currentDate)
    }

    private var chromiumVersion: String {
        #if DEBUG
        if let version = Self.chromiumVersionFromFramework() {
            return version
        }
        #endif

        if let version = Bundle.main.object(forInfoDictionaryKey: Self.chromiumInfoKey) as? String,
           !version.isEmpty {
            return version
        }

        return "Unknown"
    }

    private static func chromiumVersionFromFramework() -> String? {
        let frameworksURL = Bundle.main.privateFrameworksURL ??
            Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks")
        let infoPlistURL = frameworksURL.appendingPathComponent(
            "Phi Framework.framework/Versions/Current/Resources/Info.plist"
        )

        guard let info = NSDictionary(contentsOf: infoPlistURL) as? [String: Any],
              let version = info[frameworkShortVersionKey] as? String,
              !version.isEmpty else {
            return nil
        }

        return version
    }

    /// Attributed string for `NSTextView`: applies caption sizing and label color on plain runs; links use link styling from `linkTextAttributes`.
    private var acknowledgementsNSAttributedString: NSAttributedString {
        let format = NSLocalizedString(
            "about.acknowledgements.text",
            value: "Phi is made possible by the %1$@ open source project, Chromium's %2$@, as well as other %3$@.",
            comment: "About window - Acknowledgements sentence; the three placeholders are, in order, the Chromium project name link, Chromium's open source software link, and other open source software link"
        )
        let title = String(
            format: format,
            Self.chromiumProjectLinkMarker,
            Self.chromiumSourceLinkMarker,
            Self.otherOpenSourceLinkMarker
        )
        let mutable = NSMutableAttributedString(string: title)
        Self.replaceLinkMarker(
            in: mutable,
            marker: Self.chromiumProjectLinkMarker,
            title: NSLocalizedString(
                "about.acknowledgements.chromiumProjectLink",
                value: "Chromium",
                comment: "About window - Link text to the Chromium project home"
            ),
            url: Self.chromiumProjectURL
        )
        Self.replaceLinkMarker(
            in: mutable,
            marker: Self.chromiumSourceLinkMarker,
            title: NSLocalizedString(
                "about.acknowledgements.chromiumSourceLink",
                value: "open source software",
                comment: "About window - Link text to Chromium's open source software credits"
            ),
            url: Self.chromiumSourceURL
        )
        Self.replaceLinkMarker(
            in: mutable,
            marker: Self.otherOpenSourceLinkMarker,
            title: NSLocalizedString(
                "about.acknowledgements.otherOpenSourceLink",
                value: "open source software",
                comment: "About window - Link text to the browser's other open source software credits"
            ),
            url: Self.phiCreditsURL
        )
        let font = NSFont.systemFont(ofSize: Self.detailFontSize)
        let labelColor = NSColor.labelColor
        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.addAttributes([.font: font, .foregroundColor: labelColor], range: fullRange)
        mutable.enumerateAttribute(.link, in: fullRange) { value, range, _ in
            guard value != nil else { return }
            mutable.removeAttribute(.foregroundColor, range: range)
            mutable.addAttribute(.foregroundColor, value: NSColor.linkColor, range: range)
        }
        return mutable
    }

    private static func replaceLinkMarker(
        in attributedString: NSMutableAttributedString,
        marker: String,
        title: String,
        url: URL
    ) {
        let markerRange = (attributedString.string as NSString).range(of: marker)
        guard markerRange.location != NSNotFound else { return }

        attributedString.replaceCharacters(in: markerRange, with: title)
        attributedString.addAttributes(
            [
                .link: url,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand
            ],
            range: NSRange(location: markerRange.location, length: (title as NSString).length)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 28)

            VStack(spacing: 18) {
                AboutConchLogo(
                    mapping: selectedMapping,
                    showsSantaHat: AboutSantaHat.isVisible(on: currentDate),
                    shotCount: shotCount,
                    onRelease: fireConfetti(pulledTo:)
                )
                    .padding(.bottom, 10)
                    .accessibilityLabel(Text(NSLocalizedString(
                        "about.conch.accessibilityLabel",
                        value: "Interactive 3D conch",
                        comment: "About window - Accessible name of the draggable conch illustration"
                    )))
                    .help(NSLocalizedString(
                        "about.conch.dragHint",
                        value: "Drag to rotate the conch",
                        comment: "About window - Tooltip explaining how to interact with the conch"
                    ))

                Text(appName)
                    .font(.title2)
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                
                VStack(spacing: 2) {
                    Text(String(format: NSLocalizedString("about.versionLabel", value: "Version %@ (%@)", comment: "About window - App version and build number label"), appVersion, buildNumber))
                        .font(.system(size: Self.detailFontSize))
                        .foregroundColor(Color(NSColor.labelColor))

                    Text(String(format: NSLocalizedString("about.chromiumVersionLabel", value: "Chromium Engine Version %@", comment: "About window - Chromium engine version label"), chromiumVersion))
                        .font(.system(size: Self.detailFontSize))
                        .foregroundColor(Color(NSColor.labelColor))
                }

                VStack(spacing: 8) {
                    // Animating the font size would snap glyphs to whole pixels on every frame,
                    // so the line is drawn once at its largest size and scaled down. Both copies
                    // share a baseline, which the zero-height frame makes the center of the scaling.
                    copyrightNotice
                        .font(.system(size: Self.detailFontSize))
                        .fixedSize()
                        .opacity(showsEnlargedCopyright ? 0 : 1)
                        .overlay(alignment: .centerFirstTextBaseline) {
                            if yearBeforeRoll != nil {
                                copyrightNotice
                                    .font(enlargedCopyrightFont)
                                    .fixedSize()
                                    .frame(height: 0, alignment: .centerFirstTextBaseline)
                                    .scaleEffect(emphasizesYear ? 1 : 1 / copyrightEmphasis)
                                    .opacity(showsEnlargedCopyright ? 1 : 0)
                            }
                        }
                        .foregroundColor(Color(NSColor.labelColor))
                        .padding(.top, 5)

                    AboutAcknowledgementsTextView(
                        attributedString: acknowledgementsNSAttributedString,
                        layoutWidth: Self.acknowledgementsLayoutWidth
                    )
                    .frame(maxWidth: Self.acknowledgementsLayoutWidth)
                }
            }

            Spacer(minLength: 42)
        }
        .padding(.horizontal, 20)
        .frame(width: Self.contentSize.width, height: Self.contentSize.height)
        .background(Color(NSColor.windowBackgroundColor))
        .overlayPreferenceValue(AboutConchMouthKey.self) { mouth in
            if let mouth, !bursts.isEmpty {
                GeometryReader { proxy in
                    AboutConfettiView(bursts: bursts, origin: proxy[mouth])
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onAppear {
            currentDate = now()
            celebrateNewYearIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in currentDate = now() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: DispatchQueue.main)) { _ in currentDate = now() }
    }

    private var copyrightText: String {
        String(format: NSLocalizedString("about.copyrightNotice", value: "© %d Phinomenon. All rights reserved.", comment: "About window - Copyright notice at bottom"), currentYear)
    }

    /// Longer translations grow less, to stay inside the window.
    private var copyrightEmphasis: CGFloat {
        let font = NSFont.systemFont(ofSize: Self.detailFontSize)
        let width = (copyrightText as NSString).size(withAttributes: [.font: font]).width
        return min(1.3, (Self.contentSize.width - 12) / max(width, 1))
    }

    /// Keeps the small size's letter spacing, so the scaled-down line matches the resting one.
    private var enlargedCopyrightFont: Font {
        let size = Self.detailFontSize * copyrightEmphasis
        let font = NSFont.systemFont(ofSize: size)
        let opticalSize = NSFontDescriptor.AttributeName(rawValue: kCTFontOpticalSizeAttribute as String)
        let descriptor = font.fontDescriptor.addingAttributes([opticalSize: Self.detailFontSize])
        return Font(NSFont(descriptor: descriptor, size: size) ?? font)
    }

    @ViewBuilder private var copyrightNotice: some View {
        if let yearBeforeRoll {
            AboutRollingYearText(text: copyrightText, oldYear: yearBeforeRoll, newYear: currentYear, progress: yearRoll)
        } else {
            Text(copyrightText)
        }
    }

    /// Plays once a year, the first time the window opens in the new year. A window left open
    /// over midnight only updates its year, so the animation is never spent unseen.
    private func celebrateNewYearIfNeeded() {
        guard AboutNewYear.hasYearTurned(on: currentDate),
              lastCelebratedYear < currentYear,
              yearBeforeRoll == nil else { return }

        yearBeforeRoll = currentYear - 1
        Task {
            try? await Task.sleep(for: .seconds(0.7))
            lastCelebratedYear = currentYear
            guard !reduceMotion else {
                yearRoll = 1
                return
            }
            // Swapped in ahead of the animation, so drawing it doesn't delay the first frame.
            showsEnlargedCopyright = true
            try? await Task.sleep(for: .seconds(0.1))
            // The line is small, so it grows and rolls before the confetti draws the eye away.
            withAnimation(.spring(duration: 0.4)) { emphasizesYear = true }
            try? await Task.sleep(for: .seconds(0.5))
            withAnimation(.easeInOut(duration: 1)) { yearRoll = 1 }
            try? await Task.sleep(for: .seconds(1))
            fireConfetti(power: 1, aim: 0)
            try? await Task.sleep(for: .seconds(1))
            withAnimation(.spring(duration: 0.5), completionCriteria: .removed) {
                emphasizesYear = false
            } completion: {
                showsEnlargedCopyright = false
            }
        }
    }

    private func fireConfetti(pulledTo frame: AboutConchFrame) {
        guard AboutNewYear.isCelebrating(on: currentDate) else { return }
        fireConfetti(power: frame.pull, aim: frame.aim)
    }

    private func fireConfetti(power: Double, aim: Double) {
        guard !reduceMotion, power > 0 else { return }
        let burst = ConfettiBurst(power: power, aim: aim)
        bursts.append(burst)
        shotCount += 1
        Task {
            try? await Task.sleep(for: .seconds(ConfettiBurst.lifetime))
            bursts.removeAll { $0.id == burst.id }
        }
    }

    private var selectedMapping: AboutConchMapping {
        colorScheme == .dark ? .dark : .light
    }
}

private struct AboutConchMouthKey: PreferenceKey {
    static let defaultValue: Anchor<CGPoint>? = nil

    static func reduce(value: inout Anchor<CGPoint>?, nextValue: () -> Anchor<CGPoint>?) {
        value = value ?? nextValue()
    }
}

/// A viewpoint in the 10 × 10 conch frames.
private struct AboutConchFrame: Equatable {
    static let center = Self(row: 5, column: 5)

    var row: Int
    var column: Int

    /// 0 at rest, 1 when dragged to the nearest edge of the frames.
    var pull: Double {
        let steps = max(abs(row - Self.center.row), abs(column - Self.center.column))
        return min(Double(steps) / 4, 1)
    }

    /// Dragging left turns the shell's mouth right, and the confetti follows it.
    var aim: Double {
        min(max(Double(column - Self.center.column) / 4, -1), 1)
    }
}

private struct AboutConchLogo: View {
    let mapping: AboutConchMapping
    let showsSantaHat: Bool
    let shotCount: Int
    let onRelease: (AboutConchFrame) -> Void
    @State private var frame = AboutConchFrame.center

    var body: some View {
        AboutConchView(
            mapping: mapping,
            onFrameDisplayed: { row, column in
                let displayed = AboutConchFrame(row: row, column: column)
                guard frame != displayed else { return }
                frame = displayed
            },
            onRelease: { onRelease(frame) }
        )
        .frame(width: 112, height: 120)
        .overlay(alignment: .top) {
            if showsSantaHat {
                AboutSantaHat(row: frame.row, column: frame.column)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .keyframeAnimator(initialValue: 0.0, trigger: shotCount) { content, recoil in
            content
                .rotationEffect(.degrees(-7 * recoil))
                .offset(x: -5 * recoil, y: 6 * recoil)
        } keyframes: { _ in
            CubicKeyframe(1, duration: 0.07)
            SpringKeyframe(0, duration: 0.5, spring: .bouncy)
        }
        // Outside the recoil, so launched confetti doesn't move with the shell.
        .anchorPreference(key: AboutConchMouthKey.self, value: .point(CGPoint(x: 69, y: 84))) { $0 }
    }
}

private struct AboutSantaHat: View {
    let row: Int
    let column: Int

    static func isVisible(on date: Date, timeZone: TimeZone = .current) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.month, .day], from: date)
        guard let day = components.day else { return false }
        return components.month == 12 && (1...26).contains(day)
    }

    // The 3D hat is rendered from the same 10 × 10 viewpoints as setting_<row>-<column>.
    // Each cell includes the crown offset and the conch's occlusion of the rear brim.
    private static let atlas = NSImage(named: "about-santa-hat")?.cgImage(
        forProposedRect: nil, context: nil, hints: nil
    )

    var body: some View {
        if let atlas = Self.atlas {
            let width = atlas.width / 10
            let height = atlas.height / 10
            let cell = CGRect(x: (column - 1) * width, y: (row - 1) * height, width: width, height: height)
            if let image = atlas.cropping(to: cell) {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .frame(width: 96, height: 64)
                    .shadow(color: .black.opacity(0.17), radius: 2, x: 0, y: 1)
                    .offset(x: 4, y: -24)
            }
        }
    }
}

private struct AboutConchMapping: Equatable {
    var shadows: Double
    var midtones: Double
    var highlights: Double
    var coverage: Double = 256

    static let light = Self(shadows: 1, midtones: 0.696387993092399, highlights: 0.4919679985226069, coverage: 512)
    static let dark = Self(shadows: 0.105127427184466, midtones: 0.5108214383518463, highlights: 0.7292919779196909, coverage: 512)
}

/// Interactive logo using the existing multi-angle conch frames.
private struct AboutConchView: NSViewControllerRepresentable {
    let mapping: AboutConchMapping
    let onFrameDisplayed: (Int, Int) -> Void
    let onRelease: () -> Void

    func makeNSViewController(context: Context) -> AboutConchViewController {
        let controller = AboutConchViewController()
        controller.onFrameDisplayed = onFrameDisplayed
        controller.onRelease = onRelease
        controller.updateMapping(mapping)
        return controller
    }

    func updateNSViewController(_ controller: AboutConchViewController, context: Context) {
        controller.onRelease = onRelease
        controller.updateMapping(mapping)
    }

    static func dismantleNSViewController(_ controller: AboutConchViewController, coordinator: ()) {
        controller.tearDown()
    }
}

private final class AboutConchViewController: ConchFrameAnimationBaseViewController {
    var onRelease: (() -> Void)?
    private var mapping = AboutConchMapping.light
    override var imageNamagePrefix: String { "setting_" }
    override var usesTransparentBackground: Bool { true }
    override var transparentBackgroundGain: CGFloat { mapping.coverage }
    override var gradientStartColor: NSColor { gray(mapping.shadows) }
    override var gradientMidtoneColor: NSColor? { gray(mapping.midtones) }

    private func gray(_ value: Double) -> NSColor {
        NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }

    func updateMapping(_ mapping: AboutConchMapping) {
        guard self.mapping != mapping else { return }
        self.mapping = mapping
        guard isViewLoaded else { return }
        themChanged(h: 0, s: 0, b: mapping.highlights, refreshMapping: true)
    }

    override func loadView() {
        view = AboutConchInteractionView()
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(imageView)
        // Crop the empty source margins so the shell fills the logo's hit area.
        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 108),
            imageView.heightAnchor.constraint(equalToConstant: 171)
        ])
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        themChanged(h: 0, s: 0, b: mapping.highlights, refreshMapping: true)
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        onRelease?()
        super.mouseUp(with: event)
        NSCursor.openHand.set()
    }
}

private final class AboutConchInteractionView: NSView {
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    // Keep the logo draggable, including the decorative image subview.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }
}

/// Read-only multi-line text with clickable URLs, underline on links, and pointing-hand cursor over links (About panel acknowledgements).
private struct AboutAcknowledgementsTextView: NSViewRepresentable {
    let attributedString: NSAttributedString
    let layoutWidth: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSTextView {
        let textView = NSTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.alignment = .center
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.lineBreakMode = .byWordWrapping
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: layoutWidth, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: layoutWidth, height: 0)
        textView.maxSize = NSSize(width: layoutWidth, height: CGFloat.greatestFiniteMagnitude)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = false
        textView.autoresizingMask = []
        textView.linkTextAttributes = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
            .foregroundColor: NSColor.linkColor
        ]
        textView.textStorage?.setAttributedString(attributedString)
        return textView
    }

    func updateNSView(_ textView: NSTextView, context: Context) {
        textView.textStorage?.setAttributedString(attributedString)
        textView.textContainer?.containerSize = NSSize(width: layoutWidth, height: CGFloat.greatestFiniteMagnitude)
        textView.alignment = .center
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView textView: NSTextView, context: Context) -> CGSize? {
        let width = proposal.width.map { min($0, layoutWidth) } ?? layoutWidth
        textView.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
            return CGSize(width: width, height: 44)
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let inset = textView.textContainerInset
        let height = ceil(used.height + inset.height * 2 + 2)
        return CGSize(width: width, height: max(height, 22))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        func textView(
            _ textView: NSTextView,
            clickedOnLink link: Any,
            at charIndex: Int
        ) -> Bool {
            let url: URL?
            if let u = link as? URL {
                url = u
            } else if let s = link as? String {
                url = URL(string: s)
            } else {
                url = nil
            }
            guard let url else {
                return false
            }
//            NSWorkspace.shared.open(url)
            BrowserWindowControllersManager.shared.activeWindowController?.browserState.openTab(url.absoluteString)
            return true
        }
    }
}

#Preview {
    AboutView()
}
