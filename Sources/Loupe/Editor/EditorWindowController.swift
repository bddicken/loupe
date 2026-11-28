import AppKit
import Combine
import SwiftUI

@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    private static var open: [EditorWindowController] = []

    let model: EditorModel
    private var cancellables: Set<AnyCancellable> = []

    static func open(_ screenshot: Screenshot) {
        let controller = EditorWindowController(screenshot: screenshot)
        open.append(controller)
        DockPresence.show()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// `open(_:)` is how the app shows an editor; the editor's checks build one without showing it.
    init(screenshot: Screenshot) {
        model = EditorModel(screenshot: screenshot)
        let window = EditorWindow(model: model)
        super.init(window: window)
        window.delegate = self
        let hostingView = NSHostingView(rootView: EditorView(model: model))
        // Only the user resizes the window: switching modes (crop, background panel)
        // never grows or shrinks it. The minimum is fixed and stated here as constraints
        // (which AppKit derives the window's minimum from), rather than derived by the
        // hosting view, which would re-measure the whole editor after every change
        // (each tick of a dragged slider).
        hostingView.sizingOptions = []
        window.contentView = hostingView
        NSLayoutConstraint.activate([
            hostingView.widthAnchor.constraint(greaterThanOrEqualToConstant: EditorView.minimumSize.width),
            hostingView.heightAnchor.constraint(greaterThanOrEqualToConstant: EditorView.minimumSize.height),
        ])
        window.setContentSize(Self.initialContentSize(for: screenshot))
        window.center()
        window.setFrameAutosaveName("") // Each editor opens centered.

        // Title + "edited" dot follow the model.
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateTitle() }
            .store(in: &cancellables)
        updateTitle()

        // The copy is what's kept, so this skips the unsaved-changes sheet (`close`, not
        // `performClose`). Deferred a turn so the window isn't torn down inside the click
        // or key press that copied.
        model.closeWindow = { [weak self] in
            DispatchQueue.main.async { self?.window?.close() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func updateTitle() {
        guard let window else { return }
        window.title = model.screenshot.fileURL?.lastPathComponent ?? "Screenshot"
        window.representedURL = model.screenshot.fileURL
        window.isDocumentEdited = model.isDirty
    }

    private static func initialContentSize(for screenshot: Screenshot) -> NSSize {
        let sidebar: CGFloat = 260
        let chrome = NSSize(width: sidebar + 64, height: 64 + 56 + 40)
        let natural = screenshot.pointSize
        let visible = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame.size
        let width = min(max(natural.width + chrome.width, 900), visible.width * 0.85)
        let height = min(max(natural.height + chrome.height, 560), visible.height * 0.85)
        return NSSize(width: width, height: height)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        model.commitTextEditing?()
        guard model.isDirty else { return true }
        Self.unsavedChangesAlert().beginSheetModal(for: sender) { [weak self] response in
            guard let self, self.resolveUnsavedChanges(response) else { return }
            sender.close()
        }
        return false
    }

    /// Asks about each editor with unsaved changes before quitting. False cancels the quit.
    static func confirmQuit() -> Bool {
        for controller in open {
            controller.model.commitTextEditing?()
            guard controller.model.isDirty, let window = controller.window else { continue }
            // A close sheet is already asking about this one.
            if window.attachedSheet != nil { return false }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            guard controller.resolveUnsavedChanges(unsavedChangesAlert().runModal()) else { return false }
        }
        return true
    }

    private static func unsavedChangesAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes to this screenshot?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Don’t Save")
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = .command
        return alert
    }

    /// True if the window may close: saved, or the changes were discarded.
    private func resolveUnsavedChanges(_ response: NSApplication.ModalResponse) -> Bool {
        switch response {
        case .alertFirstButtonReturn: model.save()
        case .alertThirdButtonReturn: true
        default: false
        }
    }

    func windowWillClose(_ notification: Notification) {
        Self.open.removeAll { $0 === self }
    }
}

/// Handles the menu/key-equivalent actions (⌘C, ⌘S, ⇧⌘S, ⌘Z, ⇧⌘Z).
final class EditorWindow: NSWindow {
    private let model: EditorModel

    @MainActor
    init(model: EditorModel) {
        self.model = model
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        tabbingMode = .disallowed
    }

    @objc func copy(_ sender: Any?) {
        MainActor.assumeIsolated { model.copyToPasteboard() }
    }

    @objc func saveDocument(_ sender: Any?) {
        MainActor.assumeIsolated { _ = model.save() }
    }

    @objc func saveDocumentAs(_ sender: Any?) {
        MainActor.assumeIsolated { _ = model.saveAs() }
    }

    @objc func zoomIn(_ sender: Any?) {
        MainActor.assumeIsolated { model.zoom(by: 1.25) }
    }

    @objc func zoomOut(_ sender: Any?) {
        MainActor.assumeIsolated { model.zoom(by: 1 / 1.25) }
    }

    @objc func zoomToFit(_ sender: Any?) {
        MainActor.assumeIsolated { model.resetZoom() }
    }

    /// While a text annotation is being typed, ⌘Z / ⇧⌘Z undo the typing, not the image edits.
    private var isEditingText: Bool { firstResponder is NSText }

    @objc func undo(_ sender: Any?) {
        if isEditingText { undoManager?.undo(); return }
        MainActor.assumeIsolated { model.undo() }
    }

    @objc func redo(_ sender: Any?) {
        if isEditingText { undoManager?.redo(); return }
        MainActor.assumeIsolated { model.redo() }
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainActor.assumeIsolated {
            switch menuItem.action {
            case #selector(undo(_:)) where isEditingText: undoManager?.canUndo ?? false
            case #selector(redo(_:)) where isEditingText: undoManager?.canRedo ?? false
            case #selector(undo(_:)): model.canUndo && !model.isCropping
            case #selector(redo(_:)): model.canRedo && !model.isCropping
            default: super.validateMenuItem(menuItem)
            }
        }
    }
}
