import AppKit
import SwiftUI

struct PersistentHoverHelpSession: Equatable {
    private(set) var hoveredOwner: UUID?
    private(set) var visibleOwner: UUID?

    mutating func enter(owner: UUID) {
        hoveredOwner = owner
        visibleOwner = nil
    }

    mutating func reveal(owner: UUID) -> Bool {
        guard hoveredOwner == owner else { return false }
        visibleOwner = owner
        return true
    }

    mutating func leave(owner: UUID) -> Bool {
        guard hoveredOwner == owner else { return false }
        hoveredOwner = nil
        visibleOwner = nil
        return true
    }
}

@MainActor
private final class PersistentHoverHelpPresenter {
    static let shared = PersistentHoverHelpPresenter()

    private let displayDelay: TimeInterval = 0.45
    private var session = PersistentHoverHelpSession()
    private var pendingReveal: DispatchWorkItem?
    private lazy var panel = makePanel()

    func enter(owner: UUID, text: String) {
        pendingReveal?.cancel()
        session.enter(owner: owner)
        panel.orderOut(nil)

        let mouseLocation = NSEvent.mouseLocation
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.session.reveal(owner: owner) else { return }
            self.show(text: text, near: mouseLocation)
        }
        pendingReveal = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + displayDelay,
            execute: workItem
        )
    }

    func leave(owner: UUID) {
        guard session.leave(owner: owner) else { return }
        pendingReveal?.cancel()
        pendingReveal = nil
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        return panel
    }

    private func show(text: String, near mouseLocation: NSPoint) {
        let content = PersistentHoverHelpBubble(text: text)
        let hostingView = NSHostingView(rootView: content)
        hostingView.layoutSubtreeIfNeeded()

        let contentSize = hostingView.fittingSize
        panel.contentView = hostingView
        panel.setContentSize(contentSize)

        let fallbackFrame = NSScreen.main?.visibleFrame ?? .zero
        let visibleFrame = NSScreen.screens
            .first(where: { $0.frame.contains(mouseLocation) })?
            .visibleFrame ?? fallbackFrame
        let desiredOrigin = NSPoint(
            x: mouseLocation.x + 12,
            y: mouseLocation.y - contentSize.height - 16
        )
        let clampedOrigin = NSPoint(
            x: min(
                max(desiredOrigin.x, visibleFrame.minX + 8),
                visibleFrame.maxX - contentSize.width - 8
            ),
            y: min(
                max(desiredOrigin.y, visibleFrame.minY + 8),
                visibleFrame.maxY - contentSize.height - 8
            )
        )
        panel.setFrameOrigin(clampedOrigin)
        panel.orderFrontRegardless()
    }
}

private struct PersistentHoverHelpBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 360, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(.separator.opacity(0.7), lineWidth: 0.5)
            }
    }
}

private struct PersistentHoverHelpModifier: ViewModifier {
    let text: String
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onHover { isInside in
                if isInside {
                    PersistentHoverHelpPresenter.shared.enter(owner: owner, text: text)
                } else {
                    PersistentHoverHelpPresenter.shared.leave(owner: owner)
                }
            }
            .onDisappear {
                PersistentHoverHelpPresenter.shared.leave(owner: owner)
            }
            .accessibilityHint(Text(text))
    }
}

struct LibraryToolbarLabel: View {
    let title: String
    let systemImage: String
    let displayMode: LibraryToolbarDisplayMode

    var body: some View {
        switch displayMode {
        case .iconOnly:
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
        case .iconAndTitle:
            Label(title, systemImage: systemImage)
                .labelStyle(.titleAndIcon)
        }
    }
}

extension View {
    func persistentHelp(_ text: String) -> some View {
        modifier(PersistentHoverHelpModifier(text: text))
    }

    @ViewBuilder
    func conditionalPersistentHelp(_ text: String?) -> some View {
        if let text {
            persistentHelp(text)
        } else {
            self
        }
    }

    @ViewBuilder
    func libraryToolbarLabelStyle(_ displayMode: LibraryToolbarDisplayMode) -> some View {
        switch displayMode {
        case .iconOnly:
            labelStyle(.iconOnly)
        case .iconAndTitle:
            labelStyle(.titleAndIcon)
        }
    }

    func libraryToolbarHelp(_ title: String, detail: String? = nil) -> some View {
        persistentHelp(detail ?? title)
    }
}

enum LibraryToolbarMenuEntry {
    case action(title: String, selected: Bool?, help: String?, perform: @MainActor () -> Void)
    case submenu(String, entries: [LibraryToolbarMenuEntry])
    case divider

    static func action(
        _ title: String, selected: Bool? = nil, help: String? = nil, perform: @escaping @MainActor () -> Void
    ) -> Self {
        .action(title: title, selected: selected, help: help, perform: perform)
    }
}

struct LibraryDeferredToolbarMenu: NSViewRepresentable {
    let title: String
    let symbol: String
    let displayMode: LibraryToolbarDisplayMode
    let overflow: LibraryToolbarMenuOverflowContext
    let entries: () -> [LibraryToolbarMenuEntry]
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MenuButton {
        let button = MenuButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.menu = context.coordinator.popupMenu
        button.coordinator = context.coordinator
        button.overflow = overflow
        return button
    }

    func updateNSView(_ button: MenuButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.entries = entries
        coordinator.updateLabel(title: title, symbol: symbol, displayMode: displayMode, isEnabled: isEnabled, on: button)
        overflow.scheduleInstallation(from: button.window)
    }

    static func dismantleNSView(_ button: MenuButton, coordinator: Coordinator) {
        button.coordinator = nil
        button.overflow = nil
        coordinator.removeOverflowItem()
    }

    final class MenuButton: NSPopUpButton {
        weak var coordinator: Coordinator?
        weak var overflow: LibraryToolbarMenuOverflowContext?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            overflow?.scheduleInstallation(from: window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        let popupMenu = NSMenu()
        private let overflowMenu = NSMenu()
        private let popupTitle = NSMenuItem()
        private let overflowItem = NSMenuItem()
        private weak var toolbarItem: NSToolbarItem?
        private var currentSymbol: String?
        var entries: () -> [LibraryToolbarMenuEntry] = { [] }

        override init() {
            super.init()
            popupMenu.delegate = self
            popupMenu.autoenablesItems = false
            popupMenu.addItem(popupTitle)
            overflowMenu.delegate = self
            overflowMenu.autoenablesItems = false
            overflowMenu.addItem(NSMenuItem())
            overflowItem.submenu = overflowMenu
        }

        func updateLabel(
            title: String, symbol: String, displayMode: LibraryToolbarDisplayMode,
            isEnabled: Bool, on button: MenuButton
        ) {
            if overflowItem.title != title {
                popupTitle.title = title
                overflowItem.title = title
                button.setAccessibilityLabel(title)
            }
            if currentSymbol != symbol {
                currentSymbol = symbol
                let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                popupTitle.image = image
                overflowItem.image = image
            }
            let position: NSControl.ImagePosition = displayMode == .iconOnly ? .imageOnly : .imageLeading
            if button.imagePosition != position { button.imagePosition = position }
            if button.isEnabled != isEnabled { button.isEnabled = isEnabled }
            if overflowItem.isEnabled != isEnabled { overflowItem.isEnabled = isEnabled }
        }

        func installOverflowItem(on item: NSToolbarItem) {
            toolbarItem = item
            if item.menuFormRepresentation !== overflowItem {
                item.menuFormRepresentation = overflowItem
            }
        }

        func removeOverflowItem() {
            if let toolbarItem, toolbarItem.menuFormRepresentation === overflowItem {
                toolbarItem.menuFormRepresentation = nil
            }
            toolbarItem = nil
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            if menu === popupMenu { menu.addItem(popupTitle) }
            add(entries(), to: menu)
        }

        private func add(_ entries: [LibraryToolbarMenuEntry], to menu: NSMenu) {
            for entry in entries {
                switch entry {
                case let .action(title, selected, help, perform):
                    let item = NSMenuItem(title: title, action: #selector(performAction(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = MenuAction(perform: perform)
                    item.toolTip = help
                    if let selected {
                        item.image = NSImage(systemSymbolName: selected ? "checkmark" : "circle", accessibilityDescription: nil)
                    }
                    menu.addItem(item)
                case let .submenu(title, entries):
                    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    let submenu = NSMenu(title: title)
                    submenu.autoenablesItems = false
                    add(entries, to: submenu)
                    item.submenu = submenu
                    menu.addItem(item)
                case .divider:
                    menu.addItem(.separator())
                }
            }
        }

        @objc private func performAction(_ sender: NSMenuItem) {
            (sender.representedObject as? MenuAction)?.perform()
        }

        private struct MenuAction {
            let perform: @MainActor () -> Void
        }
    }
}


// An overflowed toolbar item can have a view with no window. Resolve its
// AppKit item through the workspace window as well as the visible control.
@MainActor
final class LibraryToolbarMenuOverflowContext {
    private weak var anchor: NSView?
    private weak var requestedWindow: NSWindow?
    private var installationScheduled = false

    func attach(_ view: NSView) {
        anchor = view
        scheduleInstallation(from: view.window)
    }

    func detach(_ view: NSView) {
        if anchor === view { anchor = nil }
    }

    func scheduleInstallation(from window: NSWindow?) {
        if let window { requestedWindow = window }
        guard !installationScheduled else { return }
        installationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            installationScheduled = false
            let window = anchor?.window ?? requestedWindow
            requestedWindow = nil
            guard let toolbar = window?.toolbar else { return }
            installOverflowMenus(in: toolbar.items)
        }
    }

    func installOverflowMenus(in items: [NSToolbarItem]) {
        for item in items {
            if let view = item.view {
                installOverflowMenus(in: view, for: item)
            }
        }
    }

    private func installOverflowMenus(in view: NSView, for item: NSToolbarItem) {
        if let button = view as? LibraryDeferredToolbarMenu.MenuButton, button.overflow === self {
            button.coordinator?.installOverflowItem(on: item)
        } else {
            for subview in view.subviews {
                installOverflowMenus(in: subview, for: item)
            }
        }
    }
}

struct LibraryToolbarMenuOverflowAnchor: NSViewRepresentable {
    let overflow: LibraryToolbarMenuOverflowContext

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.overflow = overflow
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        overflow.attach(view)
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.overflow?.detach(view)
        view.overflow = nil
    }

    final class Anchor: NSView {
        weak var overflow: LibraryToolbarMenuOverflowContext?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                overflow?.attach(self)
            } else {
                overflow?.detach(self)
            }
        }
    }
}
