import AppKit
import SwiftUI

extension SearchFieldPlacement {
    /// Keep search separate from page actions when the SDK supports the principal toolbar placement.
    static var flowlightToolbar: Self {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return .toolbarPrincipal }
        #endif
        return .toolbar
    }
}

extension View {
    /// Keep native segments sized to their localized labels instead of filling the available row.
    func compactSegmentedPicker() -> some View {
        pickerStyle(.segmented)
            .fixedSize(horizontal: true, vertical: false)
    }

    /// Each main destination owns one trailing group. Keep settings last among page actions.
    func mainPageActions<Actions: View>(for screen: SidebarItem, @ViewBuilder actions: () -> Actions) -> some View {
        toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                actions()
                Button { NSWorkspace.shared.open(Help.forScreen(screen)) } label: {
                    Image(systemName: "questionmark.circle")
                }
                .help(L("Open the documentation for %@", screen.title))
                .accessibilityLabel(L("Help"))
                .accessibilityIdentifier("toolbar.help")
            }
        }
    }

    func mainPageActions(for screen: SidebarItem) -> some View {
        mainPageActions(for: screen) { EmptyView() }
    }
}

struct PageSettingsButton: View {
    let title: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: "gearshape") }
            .help(title)
            .accessibilityLabel(title)
            .accessibilityIdentifier(identifier)
    }
}

struct PageSettingsSheet<Content: View>: View {
    let title: String
    let identifier: String
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(title, systemImage: "gearshape")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(Spacing.l)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button(L("Done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
        }
        .frame(width: 540, height: 460)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// Keeps disclosure headers actionable across the entire row, including empty space after the label.
struct FullWidthDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            FullWidthDisclosureHeader(isExpanded: configuration.$isExpanded) {
                configuration.label
            }

            if configuration.isExpanded {
                configuration.content
                    .padding(.leading, 10 + Spacing.s)
            }
        }
    }
}

/// A separate header row also works in grouped forms, where each expanded control needs its own row.
struct FullWidthDisclosureHeader<Label: View>: View {
    @Binding var isExpanded: Bool
    var horizontalPadding: CGFloat = 0
    var verticalPadding: CGFloat = 0
    @ViewBuilder var label: Label

    var body: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)
                    .accessibilityHidden(true)
                label
            }
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityValue(isExpanded ? L("Expanded") : L("Collapsed"))
        .accessibilityHint(isExpanded ? L("Collapse section") : L("Expand section"))
    }
}

/// App icons via NSWorkspace, cached by bundle path.
@MainActor
enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    /// The enclosing .app bundle of an executable path, if any.
    static func bundlePath(forExecutable path: String) -> String? {
        if let range = path.range(of: ".app/", options: .caseInsensitive) { return String(path[..<range.lowerBound]) + ".app" }
        return path.hasSuffix(".app") ? path : nil
    }

    static func icon(forExecutable path: String) -> NSImage? {
        guard !path.isEmpty else { return nil }
        let bundlePath: String
        if let range = path.range(of: ".app/", options: .caseInsensitive) {
            bundlePath = String(path[..<range.lowerBound]) + ".app"
        } else {
            bundlePath = path
        }
        if let hit = cache[bundlePath] { return hit }
        let image = NSWorkspace.shared.icon(forFile: bundlePath)
        cache[bundlePath] = image
        return image
    }
}

struct AppIconView: View {
    var path: String
    var size: CGFloat = 18

    var body: some View {
        if let bundle = AppIcons.bundlePath(forExecutable: path) {
            if FileManager.default.fileExists(atPath: bundle), let image = AppIcons.icon(forExecutable: path) {
                Image(nsImage: image).resizable().frame(width: size, height: size).accessibilityHidden(true)
            } else {
                // App isn't installed here (e.g. data imported from another Mac): monogram instead of a blank page.
                let name = (bundle as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.55, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(LinearGradient(colors: [.indigo, FL.tool], startPoint: .top, endPoint: .bottom),
                                in: RoundedRectangle(cornerRadius: size * 0.22))
                    .accessibilityHidden(true)
            }
        } else {
            // Bare executables have no icon of their own; a symbol reads better than a blank document.
            let isSystem = path.isEmpty || path.hasPrefix("/System/") || path.hasPrefix("/usr/") || path.hasPrefix("/sbin/")
            Image(systemName: isSystem ? "gearshape.fill" : "terminal.fill")
                .font(.system(size: size * 0.55, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(isSystem ? Color.gray : Color(red: 0.2, green: 0.24, blue: 0.3), in: RoundedRectangle(cornerRadius: size * 0.22))
                .accessibilityHidden(true)
        }
    }
}

struct StatTile: View {
    var title: String
    var value: String
    var systemImage: String
    var tint: Color = FL.accent
    /// A real trend for this figure, when the screen has one. Drawn as a sparkline; omitted otherwise.
    var trend: [Double]? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Label(title, systemImage: systemImage)
                .labelStyle(.titleAndIcon)
                .font(.caption).foregroundStyle(FL.muted)
            Text(value)
                .font(.system(size: 25, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.5)
                .contentTransition(.numericText())
                .motion(Motion.value, value: value)
            if let trend, trend.count > 1 {
                Sparkline(points: trend, color: tint).frame(height: 20).opacity(0.9)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.m)
        .flCard()
    }
}

/// Traffic direction and anomaly, pointed at the brand tokens so every call site (there are many) refreshes at once.
enum TrafficColors {
    static let inbound = FL.received
    static let outbound = FL.sent
    static let anomaly = FL.critical
}

/// Opens the first window at the size of the screen, so everything Flowlight shows has room. It runs once: after
/// that macOS restores whatever size the person chose.
/// Sizes the main window on a first run, then remembers where it was left.
///
/// `setFrameAutosaveName` looks like the answer and quietly isn't: SwiftUI owns the scene window's
/// restoration, so the name is rejected and nothing is ever written. Watching the window and storing the frame
/// is a few more lines and actually works.
/// Registers the AppKit window that actually hosts the main scene. This avoids title matching and gives menu-bar
/// actions a stable way to restore a closed or minimized background window.
struct MainWindowReporter: NSViewRepresentable {
    @ObservedObject var presenter: MainWindowPresenter

    func makeCoordinator() -> Coordinator { Coordinator(presenter: presenter) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { context.coordinator.attach(to: view.window) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if view.window !== context.coordinator.window {
            DispatchQueue.main.async { context.coordinator.attach(to: view.window) }
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.attach(to: nil)
    }

    @MainActor
    final class Coordinator {
        private(set) weak var window: NSWindow?
        private let presenter: MainWindowPresenter

        init(presenter: MainWindowPresenter) { self.presenter = presenter }

        func attach(to window: NSWindow?) {
            guard window !== self.window else { return }
            if let oldWindow = self.window { presenter.unregister(oldWindow) }
            self.window = window
            if let window { presenter.register(window) }
        }
    }
}

/// Reports whether the hosting window is actually on screen.
///
/// `onAppear`/`onDisappear` track the view's lifecycle, which says nothing about whether anyone can see the
/// window: it stays "appeared" when the window is minimised, fully covered, or on another Space. AppKit answers
/// the real question through `occlusionState`, and posts when it changes.
struct WindowVisibilityReporter: NSViewRepresentable {
    let report: (AnyObject, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(report: report) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // The view has no window until it is in the hierarchy.
        DispatchQueue.main.async { context.coordinator.attach(to: view.window) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        // A window can be reassigned — moved between scenes, or restored after a close.
        if view.window !== context.coordinator.window {
            DispatchQueue.main.async { context.coordinator.attach(to: view.window) }
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator {
        private(set) weak var window: NSWindow?
        private let report: (AnyObject, Bool) -> Void
        private var observer: NSObjectProtocol?

        init(report: @escaping (AnyObject, Bool) -> Void) { self.report = report }

        func attach(to window: NSWindow?) {
            guard window !== self.window else { return }
            detach()
            guard let window else { return }
            self.window = window
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self, weak window] _ in
                guard let self, let window else { return }
                self.report(window, window.occlusionState.contains(.visible))
            }
            report(window, window.occlusionState.contains(.visible))
        }

        /// Report gone before dropping the window, or a close while occluded leaves it counted forever.
        func detach() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let window { report(window, false) }
            window = nil
        }
    }
}

struct WindowSizer: NSViewRepresentable {
    private static let key = "window.mainFrame"

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            // `-FLWindow 1440x900`: a fixed frame for the screenshots, so every one is the same size whatever
            // display made it and whatever frame was last saved.
            if let size = UserDefaults.standard.string(forKey: "FLWindow"),
               case let parts = size.lowercased().split(separator: "x"), parts.count == 2,
               let w = Double(parts[0]), let h = Double(parts[1]) {
                let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
                window.setFrame(NSRect(x: screen.midX - w/2, y: screen.midY - h/2, width: w, height: h),
                                display: true, animate: false)
            } else if let saved = UserDefaults.standard.string(forKey: Self.key) {
                let frame = NSRectFromString(saved)
                // A screen that has gone away — an unplugged display — would leave the window somewhere
                // unreachable. So would a frame saved on a larger display, or one that was nudged off the right
                // edge: it still overlaps the screen, so a bare intersection test keeps it, and the window comes
                // back half outside the visible area. Fit it instead of asking whether it is hopeless.
                let screen = NSScreen.screens.first { $0.visibleFrame.intersects(frame) } ?? NSScreen.main
                window.setFrame(screen.map { Self.fit(frame, in: $0.visibleFrame) } ?? frame, display: true, animate: false)
            } else if let screen = window.screen ?? NSScreen.main {
                // Nothing saved: fill the screen so a first run doesn't hide most of the app in a small window.
                window.setFrame(screen.visibleFrame, display: true, animate: false)
            }
            coordinator.watch(window, key: Self.key)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    /// A saved frame, brought back inside the screen that will show it: no larger than the visible area, and moved
    /// rather than resized when it only needs moving, so a window someone sized deliberately keeps its size.
    static func fit(_ frame: NSRect, in visible: NSRect) -> NSRect {
        var fitted = frame
        fitted.size.width = min(fitted.width, visible.width)
        fitted.size.height = min(fitted.height, visible.height)
        fitted.origin.x = min(max(fitted.minX, visible.minX), visible.maxX - fitted.width)
        fitted.origin.y = min(max(fitted.minY, visible.minY), visible.maxY - fitted.height)
        return fitted
    }

    final class Coordinator {
        private var observers: [NSObjectProtocol] = []

        func watch(_ window: NSWindow, key: String) {
            guard observers.isEmpty else { return }
            let save = { [weak window] (_: Notification) in
                guard let window, window.isVisible else { return }
                UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: key)
            }
            let center = NotificationCenter.default
            // didResize covers a programmatic change too; didEndLiveResize alone misses everything but a drag.
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main, using: save))
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}

