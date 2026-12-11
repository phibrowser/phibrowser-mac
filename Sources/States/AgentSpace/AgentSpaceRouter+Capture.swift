// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Foundation

extension AgentSpaceRouter {
    /// `agentSpace.captureWindow` — render the agent Space's whole browser
    /// window (native AppKit chrome + web content) to a PNG.
    ///
    /// The hidden agent window is ordered out, so the WindowServer can't capture
    /// it (`CGWindowListCreateImage` needs a visible window) and its GPU web
    /// surface stays blank under `cacheDisplay`. So the caller supplies the web
    /// content it already captured over CDP — which Chromium renders regardless
    /// of window visibility — at `webPath`, and this composites it onto the
    /// chrome. `outPath` receives the PNG; the path is echoed back on success.
    /// Passive with respect to user/agent ownership, but still restricted to
    /// the task's owning driver principal.
    static func handleCaptureWindow(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let taskId = obj["taskId"] as? String,
              let outPath = obj["outPath"] as? String, !outPath.isEmpty else {
            return invalid()
        }
        let webPath = obj["webPath"] as? String
        guard callerMayControl(taskId: taskId, context: context,
                               touchKeepAlive: false) else {
            return unknownTask()
        }

        return MainActor.assumeIsolated {
            guard let windowId = AgentSpaceManager.shared.task(forTaskId: taskId)?.windowId,
                  windowId != 0 else {
                return unknownTask()
            }
            guard let controller = BrowserWindowControllersManager.shared
                    .controller(for: windowId) as? SpaceSessionWindowController else {
                return "{\"ok\":false,\"error\":\"no_window\"}"
            }
            let webImage = webPath.flatMap { NSImage(contentsOfFile: $0) }
            guard let rep = renderWindow(of: controller, webImage: webImage) else {
                return "{\"ok\":false,\"error\":\"capture_failed\"}"
            }
            guard let png = rep.representation(using: .png, properties: [:]) else {
                return "{\"ok\":false,\"error\":\"encode_failed\"}"
            }
            do {
                try png.write(to: URL(fileURLWithPath: outPath))
            } catch {
                return "{\"ok\":false,\"error\":\"write_failed\"}"
            }
            let escaped = outPath
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "{\"ok\":true,\"path\":\"\(escaped)\"}"
        }
    }

    /// The page area of the Space instance behind `controller`, as its window
    /// presents it (or would): the size a page renders at there. A presented
    /// or legacy instance is measured directly; a background instance has its
    /// page tree laid out at the shell's page area first, the way
    /// `renderWindow` composes it. A background instance never presented has
    /// no page mounted yet (its container mounts on first presentation), so
    /// it answers for the window it lives in through the Space presented
    /// there — same window and layout; only chrome of its own (a bookmark
    /// bar, a panel) can differ, until it is presented and measured directly.
    /// Nil with nothing mounted or no shell yet.
    static func pageAreaSize(of controller: SpaceSessionWindowController) -> CGSize? {
        if let size = mountedPageAreaSize(of: controller) { return size }
        guard !controller.isPresentedOrLegacy,
              let presented = controller.slot?.visibleController,
              presented !== controller else { return nil }
        return mountedPageAreaSize(of: presented)
    }

    /// The page area an agent's viewport is sized from. A hidden Space shares
    /// its shell with the Space the user is working in, so measuring it would
    /// reflow the agent's page whenever the user collapses that sidebar, opens
    /// a panel, or resizes the window, moving what the agent has just located.
    /// A hidden Space therefore answers with the size it holds, and only a
    /// presented one, or one with nothing held yet, is measured.
    @MainActor
    static func taskPageAreaSize(of controller: SpaceSessionWindowController,
                                 windowId: Int) -> CGSize? {
        let manager = AgentSpaceManager.shared
        if !controller.isPresentedOrLegacy,
           let held = manager.task(forWindowId: windowId)?.heldPageArea {
            return held
        }
        guard let size = pageAreaSize(of: controller) else { return nil }
        manager.holdPageArea(size, forWindowId: windowId)
        return size
    }

    private static func mountedPageAreaSize(of controller: SpaceSessionWindowController) -> CGSize? {
        let split = controller.mainSplitViewController
        guard split.isViewLoaded else { return nil }
        if !controller.isPresentedOrLegacy {
            guard layOutPageTreeInShell(of: controller) != nil else { return nil }
        }
        guard let size = split.webContentContainerViewController.currentWebPanelSize,
              size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// A hosted session's page tree, laid out at its shell's page area the
    /// way the shell presents a Space. A background tree stays resident in
    /// the shell, laid out but hidden; AppKit can defer autoresizing for
    /// hidden trees, and a tree never shown in the shell has no frame at all
    /// (see `ShellContentHostViewController.install`). Nil without a shell
    /// or a loaded tree.
    static func layOutPageTreeInShell(of controller: SpaceSessionWindowController) -> NSView? {
        let split = controller.mainSplitViewController
        guard split.isViewLoaded, let shell = controller.shellSplit else { return nil }
        let page = split.view
        let size = shell.contentHost.view.bounds.size
        if page.frame.size != size {
            page.frame = NSRect(origin: page.frame.origin, size: size)
        }
        page.layoutSubtreeIfNeeded()
        return page
    }

    /// The window as the user would see it, with `webImage` — the page the
    /// caller captured over CDP — drawn over the page panel.
    ///
    /// Legacy mode: the window's content view. Hosted mode: the presented
    /// session is the shell's content view; a background session — the
    /// usual agent Space — is composed the way the shell shows a Space: the
    /// window's sidebar in the column, with this session's page of it
    /// standing in for the presented one, and its page tree in the page
    /// area. The sidebar's header and bottom bar are the window's and show
    /// the presented Space. The page tree stays resident in the shell, laid
    /// out but hidden, and a hidden view draws nothing into a bitmap while
    /// its unhidden children do — so a hidden tree is drawn child by child,
    /// each where it sits.
    static func renderWindow(of controller: SpaceSessionWindowController,
                             webImage: NSImage?) -> NSBitmapImageRep? {
        guard let canvas = controller.window?.contentView else { return nil }
        let split = controller.mainSplitViewController
        let panel = split.isViewLoaded ? split.webContentContainerViewController.view : nil
        guard controller.isHosted else {
            return render(canvas: canvas, trees: [(canvas, canvas.bounds)],
                          panel: panel.map { ($0, $0.convert($0.bounds, to: canvas)) },
                          webImage: webImage)
        }
        if controller.isPresented {
            return render(canvas: canvas, trees: [(canvas, canvas.bounds)],
                          panel: panel.map { ($0, $0.convert($0.bounds, to: canvas)) },
                          webImage: webImage)
        }
        guard let shell = controller.shellSplit,
              let page = layOutPageTreeInShell(of: controller) else { return nil }
        let pageArea = shell.contentHost.view.convert(shell.contentHost.view.bounds, to: canvas)
        let column = shell.sidebarHost.view.convert(shell.sidebarHost.view.bounds, to: canvas)
        var trees: [(NSView, NSRect)] = []
        let sidebar = shell.isSidebarCollapsed || column.width < 1 ? nil : shell.sidebar
        if let sidebar {
            trees.append((sidebar.view, column))
        }
        trees.append((page, pageArea))
        let panelRect = panel.map { placement(of: $0, in: canvas, tree: page, treeRect: pageArea) }
        let draw = {
            render(canvas: canvas, backdrop: shell.contentHost.backdrop.presentedFillColor,
                   trees: trees,
                   panel: panel.flatMap { p in panelRect.map { (p, $0) } },
                   webImage: webImage)
        }
        guard let sidebar else { return draw() }
        return sidebar.withPageShown(split.sidebarPage, draw)
    }

    /// Draws the `trees` — each at its rect in `canvas` coordinates — over
    /// `backdrop`, then `webImage` over `panel`.
    private static func render(canvas: NSView, backdrop: CGColor? = nil,
                               trees: [(NSView, NSRect)],
                               panel: (NSView, NSRect)?,
                               webImage: NSImage?) -> NSBitmapImageRep? {
        let bounds = canvas.bounds
        guard bounds.width > 1, bounds.height > 1,
              let rep = canvas.bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }
        if trees.contains(where: { $0.0 === canvas }) {
            canvas.cacheDisplay(in: bounds, to: rep)
        }
        guard let gctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gctx
        defer { NSGraphicsContext.restoreGraphicsState() }
        if let backdrop, let color = NSColor(cgColor: backdrop) {
            color.setFill()
            bounds.fill()
        }
        for (tree, rect) in trees where tree !== canvas {
            draw(tree, at: rect, in: canvas)
        }
        // Draw the CDP-captured web content over its (blank) panel region.
        if let webImage, let panel {
            let panelRect = panel.1
            // Back the page with white first: a CDP capture is transparent
            // where the page paints no background, and a real browser shows
            // white there, not the chrome behind it.
            NSColor.white.setFill()
            panelRect.fill()
            webImage.draw(in: panelRect, from: .zero,
                          operation: .sourceOver, fraction: 1.0)
        }
        return rep
    }

    /// Draws `tree` at `rect`; a hidden tree contributes its unhidden
    /// children, each where it sits within `rect`.
    private static func draw(_ tree: NSView, at rect: NSRect, in canvas: NSView) {
        guard tree.isHidden else {
            drawView(tree, at: rect)
            return
        }
        for child in tree.subviews where !child.isHidden {
            drawView(child, at: placement(of: child, in: canvas, tree: tree, treeRect: rect))
        }
    }

    private static func drawView(_ view: NSView, at rect: NSRect) {
        let bounds = view.bounds
        guard bounds.width >= 1, bounds.height >= 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0,
                 respectFlipped: true, hints: nil)
    }

    /// Where `view` — a descendant of `tree`, drawn at `treeRect` — lands in
    /// `canvas`: through the window when both share it, else by offset.
    private static func placement(of view: NSView, in canvas: NSView,
                                  tree: NSView, treeRect: NSRect) -> NSRect {
        if let window = view.window, window === canvas.window {
            return view.convert(view.bounds, to: canvas)
        }
        let frame = tree.convert(view.bounds, from: view)
        let y = tree.isFlipped ? treeRect.maxY - frame.maxY : treeRect.minY + frame.minY
        return NSRect(x: treeRect.minX + frame.minX, y: y,
                      width: frame.width, height: frame.height)
    }
}
