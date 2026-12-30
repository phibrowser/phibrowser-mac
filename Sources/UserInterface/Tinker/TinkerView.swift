// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI

struct TinkerView: View {
    static var title: String {
        NSLocalizedString("tinker.title", value: "Tinker", comment: "Tinker panel - Name of the feature that adjusts small interface details; the window's title and the title under the logo")
    }

    // Settings names the same parts where Tinker overrides its text size.
    static var sidebarTitle: String {
        NSLocalizedString("tinker.textSize.sidebar", value: "Sidebar", comment: "Tinker panel - Slider for the text size of the sidebar, in points; also named in Settings when it overrides Text size")
    }
    static var addressBarTitle: String {
        NSLocalizedString("tinker.textSize.addressBar", value: "Address bar", comment: "Tinker panel - Slider for the text size of the address bar above the web page, in points; also named in Settings when it overrides Text size")
    }
    static var omniboxTitle: String {
        NSLocalizedString("tinker.textSize.omnibox", value: "Omnibox", comment: "Tinker panel - Slider for the text size of the Omnibox, in points; also named in Settings when it overrides Text size")
    }

    @AppStorage(Tinker.Key.pageMargin.rawValue) private var pageMargin: Int?
    @AppStorage(Tinker.Key.fullScreenWithoutMargin.rawValue) private var fullScreenWithoutMargin = false
    @AppStorage(Tinker.Key.pageCornerRadius.rawValue) private var pageCornerRadius: Int?
    @AppStorage(Tinker.Key.sidebarTextSize.rawValue) private var sidebarTextSize: Int?
    @AppStorage(Tinker.Key.addressBarTextSize.rawValue) private var addressBarTextSize: Int?
    @AppStorage(Tinker.Key.omniboxTextSize.rawValue) private var omniboxTextSize: Int?
    @AppStorage(Tinker.Key.pinnedTabColumns.rawValue) private var pinnedTabColumns: Int?
    @AppStorage(Tinker.Key.compactPinnedTabs.rawValue) private var compactPinnedTabs = false
    @AppStorage(Tinker.Key.compactTabStrip.rawValue) private var compactTabStrip = false
    @AppStorage(Tinker.Key.balancedBookmarkBar.rawValue) private var balancedBookmarkBar = false
    @AppStorage(Tinker.Key.glassWindow.rawValue) private var glassWindow = false
    @AppStorage(Tinker.Key.glassWindowStyle.rawValue) private var glassWindowStyle = Tinker.GlassStyle.clear
    @AppStorage(Tinker.Key.glassWindowThemeOpacity.rawValue) private var glassWindowThemeOpacity: Int?
    @AppStorage(Tinker.Key.glassOmnibox.rawValue) private var glassOmnibox = false
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @State private var headers = Self.loadHeaders()
    @State private var headerLayout = Self.headerLayout(for: PhiPreferences.GeneralSettings.loadLayoutMode())

    @AppStorage(PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue)
    private var edgeToEdge = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.defaultValue
    @AppStorage(PhiPreferences.GeneralSettings.interfaceTextSizeKey)
    private var interfaceTextSize: InterfaceTextSize = .standard
    @AppStorage(PhiPreferences.GeneralSettings.layoutModeKey)
    private var layoutModeRawValue: String = PhiPreferences.GeneralSettings.loadLayoutMode().rawValue

    private var sidebarUnavailableNote: String? {
        guard layoutModeRawValue == LayoutMode.comfortable.rawValue else { return nil }
        return NSLocalizedString("tinker.sidebar.comfortableNote", value: "The Comfortable layout has no sidebar.", comment: "Tinker panel - Tooltip of the dimmed adjustments that only affect the sidebar while the Comfortable layout, which has no sidebar, is in use")
    }

    static let minHeight: CGFloat = 240
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 460)
        .frame(minHeight: Self.minHeight, maxHeight: contentHeight ?? .infinity)
        // Off the title bar's edge, or the content would scroll under the close button.
        .padding(.top, 1)
        .background {
            Color.clear
                .themedBackground(PhiPreferences.fixedWindowBackground)
                .ignoresSafeArea()
        }
        // The tab strip's menu changes some of Comfortable's buttons too.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            headers = Self.loadHeaders()
        }
        .onChange(of: layoutModeRawValue) {
            headerLayout = Self.headerLayout(for: PhiPreferences.GeneralSettings.loadLayoutMode())
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading

            section(NSLocalizedString("tinker.page.sectionTitle", value: "Page", comment: "Tinker panel - Title of the section that adjusts the margin and corners of the web page area")) {
                sliderRow(
                    NSLocalizedString("tinker.page.margin", value: "Page margin", comment: "Tinker panel - Slider for the space around the web page area, in points; also named in Settings when it overrides Edge-to-edge content"),
                    key: .pageMargin, stored: pageMargin,
                    fallback: edgeToEdge ? 0 : Int(WebContentConstant.edgesSpacing),
                    range: Tinker.pageMarginRange
                )
                Divider()
                switchRow(
                    NSLocalizedString("tinker.page.fullScreenWithoutMargin", value: "No margin in full screen", comment: "Tinker panel - Switch that removes the space around the web page area only in full screen; also named in Settings when it overrides Edge-to-edge content"),
                    key: .fullScreenWithoutMargin, isOn: fullScreenWithoutMargin
                )
                Divider()
                sliderRow(
                    NSLocalizedString("tinker.page.cornerRadius", value: "Corner radius", comment: "Tinker panel - Slider for how round the corners of the web page area are, in points"),
                    key: .pageCornerRadius, stored: pageCornerRadius,
                    fallback: Int(LiquidGlassCompatible.webContentContainerCornerRadius),
                    range: Tinker.pageCornerRadiusRange
                )
            }

            section(NSLocalizedString("tinker.textSize.sectionTitle", value: "Text size", comment: "Tinker panel - Title of the section that sets text sizes for single parts of the browser")) {
                sliderRow(
                    Self.sidebarTitle,
                    key: .sidebarTextSize, stored: sidebarTextSize,
                    fallback: interfaceTextSize.titleSize,
                    range: InterfaceTextSize.titleSizeRange,
                    unavailableNote: sidebarUnavailableNote
                )
                Divider()
                sliderRow(
                    Self.addressBarTitle,
                    key: .addressBarTextSize, stored: addressBarTextSize,
                    fallback: interfaceTextSize.titleSize,
                    range: InterfaceTextSize.titleSizeRange,
                    unavailableNote: layoutModeRawValue == LayoutMode.performance.rawValue
                        ? NSLocalizedString("tinker.textSize.addressBar.performanceNote", value: "For the Balanced and Comfortable layouts. In Performance, the address bar follows the sidebar text size.", comment: "Tinker panel - Tooltip of the dimmed Address bar text size slider while the Performance layout is in use")
                        : nil
                )
                Divider()
                sliderRow(
                    Self.omniboxTitle,
                    key: .omniboxTextSize, stored: omniboxTextSize,
                    fallback: interfaceTextSize.titleSize,
                    range: InterfaceTextSize.titleSizeRange
                )
            }

            section(NSLocalizedString("tinker.pinnedTabs.sectionTitle", value: "Pinned tabs in the sidebar", comment: "Tinker panel - Title of the section that adjusts the grid of pinned tabs in the sidebar")) {
                row(
                    NSLocalizedString("tinker.pinnedTabs.columns", value: "Columns", comment: "Tinker panel - Menu for how many pinned tabs sit in one row of the sidebar grid"),
                    resets: .pinnedTabColumns, isChanged: pinnedTabColumns != nil,
                    unavailableNote: sidebarUnavailableNote
                ) { title in
                    Picker(title, selection: Binding(
                        get: { pinnedTabColumns },
                        set: { Tinker.set($0, for: .pinnedTabColumns) }
                    )) {
                        Text(NSLocalizedString("tinker.pinnedTabs.columns.automatic", value: "Automatic", comment: "Tinker panel - Pinned tab columns option that fits the count to the sidebar width"))
                            .tag(Int?.none)
                        Divider()
                        ForEach(Tinker.pinnedTabColumnsRange, id: \.self) { count in
                            Text(count.formatted()).tag(Optional(count))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
                Divider()
                switchRow(
                    NSLocalizedString("tinker.pinnedTabs.compact", value: "Compact size", comment: "Tinker panel - Switch that makes pinned tabs in the sidebar grid smaller and sets them closer together"),
                    key: .compactPinnedTabs, isOn: compactPinnedTabs,
                    unavailableNote: sidebarUnavailableNote
                )
            }

            section(NSLocalizedString("tinker.tabStrip.sectionTitle", value: "Tab strip", comment: "Tinker panel - Title of the section that adjusts the horizontal row of tabs at the top of the window")) {
                switchRow(
                    NSLocalizedString("tinker.tabStrip.compact", value: "Compact size", comment: "Tinker panel - Switch that makes the horizontal row of tabs at the top of the window less tall, in the Comfortable layout"),
                    key: .compactTabStrip, isOn: compactTabStrip,
                    unavailableNote: layoutModeRawValue == LayoutMode.comfortable.rawValue
                        ? nil
                        : NSLocalizedString("tinker.tabStrip.otherLayoutsNote", value: "Only for the Comfortable layout.", comment: "Tinker panel - Tooltip of the dimmed Compact size switch for the tab strip while a layout other than Comfortable is in use")
                )
            }

            section(NSLocalizedString("tinker.bookmarks.sectionTitle", value: "Bookmarks", comment: "Tinker panel - Title of the section that chooses where bookmarks are shown")) {
                switchRow(
                    NSLocalizedString("tinker.bookmarks.alwaysUseBar", value: "Always use bookmark bar", comment: "Tinker panel - Switch that shows bookmarks in a bar below the address bar instead of in the sidebar, in the Balanced layout"),
                    key: .balancedBookmarkBar, isOn: balancedBookmarkBar,
                    unavailableNote: layoutModeRawValue == LayoutMode.balanced.rawValue
                        ? nil
                        : NSLocalizedString("tinker.bookmarks.otherLayoutsNote", value: "Only for the Balanced layout.", comment: "Tinker panel - Tooltip of the dimmed Always use bookmark bar switch while a layout other than Balanced is in use")
                )
            }

            if #available(macOS 26.0, *) {
                section(NSLocalizedString("tinker.glass.sectionTitle", value: "Liquid Glass", comment: "Tinker panel - Title of the section that chooses which parts of the browser use Apple's Liquid Glass material; keep Apple's name for it")) {
                    switchRow(
                        NSLocalizedString("tinker.glass.window", value: "Window background", comment: "Tinker panel - Switch that makes the browser window's background, behind the sidebar and around the page, Liquid Glass"),
                        key: .glassWindow, isOn: glassWindow
                    )
                    Divider()
                    row(
                        NSLocalizedString("tinker.glass.windowStyle", value: "Window glass style", comment: "Tinker panel - Menu for which of Apple's two Liquid Glass styles the window background uses"),
                        resets: .glassWindowStyle, isChanged: glassWindowStyle != .clear,
                        unavailableNote: windowGlassUnavailableNote
                    ) { title in
                        Picker(title, selection: Binding(
                            get: { glassWindowStyle },
                            set: { Tinker.set($0 == .clear ? nil : $0.rawValue, for: .glassWindowStyle) }
                        )) {
                            Text(NSLocalizedString("tinker.glass.style.clear", value: "Clear", comment: "Tinker panel - Liquid Glass style option: Apple's clear glass, which shows most of what is behind it"))
                                .tag(Tinker.GlassStyle.clear)
                            Text(NSLocalizedString("tinker.glass.style.regular", value: "Regular", comment: "Tinker panel - Liquid Glass style option: Apple's regular glass, which blurs what is behind it more"))
                                .tag(Tinker.GlassStyle.regular)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                    }
                    Divider()
                    sliderRow(
                        NSLocalizedString("tinker.glass.windowThemeColor", value: "Window theme color", comment: "Tinker panel - Slider for how strongly the Space's theme color shows over the window's Liquid Glass, in percent; 0% is glass with no color"),
                        key: .glassWindowThemeOpacity, stored: glassWindowThemeOpacity,
                        fallback: Int((theme.windowOverlayOpacity(for: appearance) * 100).rounded()),
                        range: Tinker.glassWindowThemeOpacityRange, step: 5,
                        valueText: { (Double($0) / 100).formatted(.percent.precision(.fractionLength(0))) },
                        unavailableNote: windowGlassUnavailableNote
                    )
                    Divider()
                    switchRow(
                        NSLocalizedString("tinker.glass.omnibox", value: "Omnibox", comment: "Tinker panel - Switch that gives the Omnibox a Liquid Glass background"),
                        key: .glassOmnibox, isOn: glassOmnibox
                    )
                }
            }

            section(
                NSLocalizedString("tinker.header.sectionTitle", value: "Header buttons", comment: "Tinker panel - Title of the section that chooses which buttons the page header shows, and in what order; tabs at the top of its card switch between the layouts"),
                accessory: resetButton(isChanged: header != .standard(in: headerLayout)) {
                    setHeader(.standard(in: headerLayout))
                }
            ) {
                headerLayoutPicker
                    .padding(.top, 12)
                TinkerHeaderEditor(layout: headerLayout, arrangement: header, onChange: setHeader)
            }

            footer
        }
        .padding(.horizontal, 20)
        .padding(.top, 7)
        .padding(.bottom, 20)
    }

    private var heading: some View {
        VStack(spacing: 0) {
            Image(.tinkerLogo)
                .resizable()
                .scaledToFit()
                .frame(height: 48)
                .accessibilityHidden(true)
            Text(Self.title)
                .font(.system(size: 20, weight: .bold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 10)
            Text(NSLocalizedString("tinker.description", value: "Customize your Phi to your heart's content.", comment: "Tinker panel - Description under the panel's title: an invitation to adjust the browser's look freely"))
                .font(.system(size: 13))
                .themedForeground(.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        .themedForeground(.textPrimary)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
    }

    // MARK: Header buttons

    private var header: HeaderArrangement {
        headers[headerLayout] ?? .standard(in: headerLayout)
    }

    private func setHeader(_ arrangement: HeaderArrangement) {
        headers[headerLayout] = arrangement
        Tinker.setHeaderArrangement(arrangement, in: headerLayout)
    }

    private static func loadHeaders() -> [LayoutMode: HeaderArrangement] {
        Dictionary(uniqueKeysWithValues: Tinker.headerLayouts.map { ($0, Tinker.headerArrangement(in: $0)) })
    }

    private static func headerLayout(for layout: LayoutMode) -> LayoutMode {
        Tinker.headerLayouts.contains(layout) ? layout : .balanced
    }

    private var headerLayoutPicker: some View {
        Picker(NSLocalizedString("tinker.header.layoutPicker", value: "Layout", comment: "Tinker panel - Accessibility label of the tabs that switch the Header buttons section between the Balanced and Comfortable layouts"), selection: $headerLayout) {
            ForEach(Tinker.headerLayouts) { layout in
                Text(layout.displayName).tag(layout)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(NSLocalizedString("tinker.footer.note", value: "These override Settings. Some combinations may not look their best.", comment: "Tinker panel - Note at the bottom: values set in the panel win over the matching settings, and not every combination is designed to look good"))
                .font(.system(size: 11))
                .themedForeground(.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(NSLocalizedString("tinker.footer.resetAllButton", value: "Reset All", comment: "Tinker panel - Button that returns every adjustment in the panel to its default")) {
                Tinker.resetAll()
            }
            .disabled(!hasChanges)
        }
    }

    private var windowGlassUnavailableNote: String? {
        glassWindow ? nil
            : NSLocalizedString("tinker.glass.windowOffNote", value: "Turn on Liquid Glass for the window background first.", comment: "Tinker panel - Tooltip of the dimmed glass style menu and theme color slider while the Window background switch above them is off")
    }

    private var hasChanges: Bool {
        pageMargin != nil || fullScreenWithoutMargin || pageCornerRadius != nil
            || sidebarTextSize != nil || addressBarTextSize != nil || omniboxTextSize != nil
            || pinnedTabColumns != nil || compactPinnedTabs || compactTabStrip || balancedBookmarkBar
            || glassWindow || glassWindowStyle != .clear || glassWindowThemeOpacity != nil || glassOmnibox
            || headers.contains { $0.value != .standard(in: $0.key) }
    }

    private func section(
        _ title: String,
        accessory: some View = EmptyView(),
        @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .themedForeground(.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                accessory
            }
            .padding(.trailing, 12)
            SettingsDetailCard(content: content)
        }
    }

    private func row(
        _ title: String,
        resets key: Tinker.Key,
        isChanged: Bool,
        unavailableNote: String? = nil,
        @ViewBuilder control: (String) -> some View
    ) -> some View {
        let dimming = unavailableNote == nil ? 1 : 0.4
        return HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 13))
                .themedForeground(.textPrimary)
                .lineLimit(1)
                .accessibilityHidden(true)
                .opacity(dimming)
            Spacer(minLength: 8)
            // Before the control, which then stays at the card's edge.
            resetButton(isChanged: isChanged) { Tinker.set(nil, for: key) }
            HStack(spacing: 8) {
                control(title)
            }
            .disabled(unavailableNote != nil)
            .compositingGroup()
            .opacity(dimming)
        }
        .contentShape(Rectangle())
        .help(unavailableNote ?? "")
        .frame(height: 38)
    }

    private func switchRow(_ title: String, key: Tinker.Key, isOn: Bool, unavailableNote: String? = nil) -> some View {
        row(title, resets: key, isChanged: isOn, unavailableNote: unavailableNote) { title in
            Toggle(title, isOn: Binding(
                get: { isOn },
                set: { Tinker.set($0 ? true : nil, for: key) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .themedTint(.themeColor)
        }
    }

    private func sliderRow(
        _ title: String,
        key: Tinker.Key,
        stored: Int?,
        fallback: Int,
        range: ClosedRange<Int>,
        step: Int = 1,
        valueText: (Int) -> String = pointText,
        unavailableNote: String? = nil
    ) -> some View {
        let value = min(max(stored ?? fallback, range.lowerBound), range.upperBound)
        let valueText = valueText(value)
        return row(title, resets: key, isChanged: stored != nil, unavailableNote: unavailableNote) { title in
            TinkerSlider(
                title: title, value: value, defaultValue: fallback, range: range, step: step, valueText: valueText
            ) {
                // Back at the default there is nothing left to override.
                Tinker.set($0 == fallback ? nil : $0, for: key)
            }
            .frame(width: 140)
            Text(valueText)
                .font(.system(size: 12).monospacedDigit())
                .themedForeground(stored == nil ? .textTertiary : .textPrimary)
                .frame(width: 36, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }

    private static func pointText(_ value: Int) -> String {
        String(
            format: NSLocalizedString("tinker.pointValue", value: "%lld pt", comment: "Tinker panel - A size in points beside its slider; %lld is a whole number"),
            value
        )
    }

    private func resetButton(isChanged: Bool, reset: @escaping () -> Void) -> some View {
        let title = NSLocalizedString("tinker.resetButton", value: "Reset", comment: "Tinker panel - Tooltip and accessibility label of the small button that returns one adjustment to its default")
        return Button(action: reset) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 11, weight: .medium))
                .themedForeground(.textSecondary)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isChanged ? title : "")
        .accessibilityLabel(title)
        .opacity(isChanged ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: isChanged)
        .disabled(!isChanged)
        .accessibilityHidden(!isChanged)
    }
}

#Preview {
    TinkerView()
}
