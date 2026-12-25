import AppKit
import ApplicationServices

// The bar in Open and Save dialogs. Those belong to the app that shows them, not to Finder, so there is no script to
// ask: the dialog is read, and sent to another folder, through Accessibility. Only the frontmost app is looked at, and
// in it only windows that macOS itself labels as an Open or Save dialog.

/// What is known about a dialog. All rects are in window server coordinates (origin at the top left).
struct FileDialog: @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    var frame: CGRect
    /// Where the bar goes, relative to the dialog's top left corner.
    var barOffset: CGRect
    /// What the dialog's own folder menu says, e.g. "Downloads".
    var folderName: String
    /// Empty when no item tells it: an empty folder, Recents, search results.
    var path: String
}

/// Reads and drives dialogs. The calls wait for the other app, so all of them run on one background queue.
final class DialogBridge: @unchecked Sendable {
    let queue = DispatchQueue(label: "DialogBridge", qos: .userInitiated)
    private static let labels: Set<String> = ["open-panel", "save-panel"]

    static var allowed: Bool { AXIsProcessTrusted() }

    /// macOS shows its own question, with a button that opens the right page of System Settings.
    static func askForPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    // MARK: Accessibility

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func string(_ element: AXUIElement, _ name: String) -> String { value(element, name) as? String ?? "" }

    /// The first few elements only: a folder can have thousands of items.
    private static func elements(_ element: AXUIElement, _ name: String = kAXChildrenAttribute, limit: Int = 40) -> [AXUIElement] {
        var result: CFArray?
        guard AXUIElementCopyAttributeValues(element, name as CFString, 0, limit, &result) == .success else { return [] }
        return result as? [AXUIElement] ?? []
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = value(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = value(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin),
              AXValueGetValue(size as! AXValue, .cgSize, &rect.size) else { return nil }
        return rect
    }

    private static func isDialog(_ element: AXUIElement) -> Bool { labels.contains(string(element, kAXIdentifierAttribute)) }

    private static func find(_ element: AXUIElement, depth: Int, where matches: (AXUIElement) -> Bool) -> AXUIElement? {
        if matches(element) { return element }
        guard depth > 0 else { return nil }
        for child in elements(element) {
            if let found = find(child, depth: depth - 1, where: matches) { return found }
        }
        return nil
    }

    // MARK: Reading

    /// The dialog the app shows, a window of its own or a sheet on one of its windows.
    static func dialog(ofApp pid: pid_t) -> FileDialog? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        for window in elements(app, kAXWindowsAttribute) {
            if isDialog(window) { return read(window, pid: pid) }
            // only the sheets are looked into, never the window's own contents
            for child in elements(window) where string(child, kAXRoleAttribute) == kAXSheetRole {
                if isDialog(child) { return read(child, pid: pid) }
            }
        }
        return nil
    }

    static func frame(of dialog: FileDialog) -> CGRect? { frame(dialog.element) }

    private static func read(_ element: AXUIElement, pid: pid_t) -> FileDialog? {
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard let bounds = frame(element), bounds.width > 0 else { return nil }
        guard let menu = find(element, depth: 3, where: { string($0, kAXIdentifierAttribute) == "where popup" }) else { return nil }
        let name = string(menu, kAXValueAttribute)
        let views: Set<String> = ["ColumnView", "ListView", "IconView"]
        let view = find(element, depth: 5) { views.contains(string($0, kAXIdentifierAttribute)) }
        var bar = barRect(in: element, bounds: bounds)
        if Prefs.placement == .top, let menuFrame = frame(menu) {
            if let row = rowAbove(menu, menuFrame, bounds: bounds) {
                bar = row
            } else if let view, let row = topRow(over: view, under: menuFrame, bounds: bounds) {
                bar = row
            }
        }
        return FileDialog(element: element, pid: pid, frame: bounds,
                          barOffset: bar.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                          folderName: name, path: view.flatMap { folder(shownBy: $0, named: name) } ?? "")
    }

    /// The empty strip above the dialog's toolbar, about 19 pt high, as wide as the toolbar's controls: any wider and
    /// the bar would stick out of the window's rounded corner. Nil when the toolbar is not the topmost row.
    /// `dialogBarHeight` and `dialogOffset` (see `defaults write`) adjust it.
    private static func rowAbove(_ menu: AXUIElement, _ menuFrame: CGRect, bounds: CGRect) -> CGRect? {
        let gap = menuFrame.minY - bounds.minY
        guard (16...40).contains(gap), let parent = value(menu, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
        let controls = elements(parent as! AXUIElement).compactMap(frame).filter { abs($0.midY - menuFrame.midY) < 4 && $0.width > 0 }
        guard let left = controls.map(\.minX).min(), let right = controls.map(\.maxX).max(), right - left >= 180 else { return nil }
        let wanted = Prefs.metric("dialogBarHeight")
        let height = wanted > 0 ? wanted : min(28, gap - 2)
        return CGRect(x: left, y: menuFrame.minY - 1 - height + Prefs.metric("dialogOffset"), width: right - left, height: height)
    }

    /// The empty strip between the dialog's toolbar and its files, about 20 pt high. Nil when there is none, or when
    /// something else sits between the two.
    private static func topRow(over view: AXUIElement, under toolbar: CGRect, bounds: CGRect) -> CGRect? {
        // the files scroll inside this one; the view itself can be larger than what is seen of it
        var area = view
        if string(view, kAXRoleAttribute) == kAXBrowserRole {
            guard let inner = elements(view).first(where: { string($0, kAXRoleAttribute) == kAXScrollAreaRole }) else { return nil }
            area = inner
        } else {
            for _ in 0..<4 where string(area, kAXRoleAttribute) != kAXScrollAreaRole {
                guard let parent = value(area, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
                area = parent as! AXUIElement
            }
        }
        guard string(area, kAXRoleAttribute) == kAXScrollAreaRole, let files = frame(area) else { return nil }
        let gap = files.minY - toolbar.maxY, width = min(files.maxX, bounds.maxX) - files.minX
        guard (18...40).contains(gap), width >= 180 else { return nil }
        let height = min(28, gap - 1)
        return CGRect(x: files.minX, y: files.minY - height, width: width, height: height)
    }

    /// The free stretch of the row with the Cancel button. If other buttons (New Folder, Options) leave too little
    /// of it, the bar goes right under the dialog instead.
    private static func barRect(in element: AXUIElement, bounds: CGRect) -> CGRect {
        let height: CGFloat = 28
        let below = CGRect(x: bounds.minX, y: bounds.maxY + 4, width: bounds.width, height: height)
        guard let cancel = find(element, depth: 3, where: { string($0, kAXIdentifierAttribute) == "CancelButton" }),
              let button = frame(cancel) else { return below }
        // the sidebar reaches down to the bottom edge
        var left = bounds.minX + 12
        func look(at parent: AXUIElement, depth: Int) {
            for child in elements(parent) where !CFEqual(child, cancel) {
                let role = string(child, kAXRoleAttribute)
                guard let rect = frame(child), rect.minX < button.minX, rect.maxY > button.minY, rect.minY < button.maxY else { continue }
                if role == kAXGroupRole || role == kAXSplitGroupRole, rect.maxX > button.minX {
                    if depth > 0 { look(at: child, depth: depth - 1) }  // spans the row: only what is inside takes up room
                } else if rect.width > 0 {
                    left = max(left, rect.maxX + 12)
                }
            }
        }
        look(at: element, depth: 3)
        let width = button.minX - 12 - left
        guard width >= 180 else { return below }
        return CGRect(x: left, y: button.midY - height / 2, width: width, height: height)
    }

    /// Items carry a reference to their file, so the folder is known exactly. It has to agree with the name in the
    /// dialog's folder menu; in Recents and search results it does not, and no path is better than a wrong one.
    private static func folder(shownBy view: AXUIElement, named name: String) -> String? {
        func agrees(_ path: String) -> Bool {
            name == (path as NSString).lastPathComponent || name == FileManager.default.displayName(atPath: path)
        }
        let columns = elements(view, "AXColumns")
        guard string(view, kAXRoleAttribute) == kAXBrowserRole, !columns.isEmpty else {
            return firstFile(in: view, depth: 5).map { ($0 as NSString).deletingLastPathComponent }.flatMap { agrees($0) ? $0 : nil }
        }
        for column in columns.reversed() {
            for list in elements(column, kAXContentsAttribute) {
                if let selected = elements(list, kAXSelectedChildrenAttribute, limit: 1).first, let file = firstFile(in: selected, depth: 2) {
                    if agrees(file) { return file }  // the folder picked in this column; the next one shows what is in it
                    let parent = (file as NSString).deletingLastPathComponent
                    return agrees(parent) ? parent : nil
                }
                if let file = firstFile(in: list, depth: 2) {
                    let parent = (file as NSString).deletingLastPathComponent
                    if agrees(parent) { return parent }
                }
            }
        }
        return nil
    }

    private static func firstFile(in element: AXUIElement, depth: Int) -> String? {
        if let url = value(element, kAXURLAttribute) as? NSURL, url.isFileURL, let path = url.filePathURL?.path { return path }
        guard depth > 0 else { return nil }
        for child in elements(element, limit: 12) {
            if let found = firstFile(in: child, depth: depth - 1) { return found }
        }
        return nil
    }

    // MARK: Going to a folder

    /// Uses the dialog's own Go to Folder box (⇧⌘G). The dialog takes that key only from the keyboard, not when it is
    /// sent to the app, so every key press first makes sure the dialog's app is still the active one.
    func go(to path: String, in dialog: FileDialog, _ completion: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            let ok = Self.goToFolder(path, in: dialog)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(ok) } }
        }
    }

    private static func goToFolder(_ path: String, in dialog: FileDialog) -> Bool {
        // the key that was pressed in the bar has to be up again, or its modifiers would mix with ours
        wait(1) { !CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand) }
        guard self.dialog(ofApp: dialog.pid) != nil, press(kVK_G, [.maskCommand, .maskShift], app: dialog.pid) else { return false }
        var field: AXUIElement?
        wait(1.5) {
            field = pathField(ofApp: dialog.pid)
            return field != nil
        }
        guard let field else { return false }
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, path as CFTypeRef) == .success,
              wait(0.5, until: { string(field, kAXValueAttribute) == path })
        else {
            _ = press(kVK_Esc, [], app: dialog.pid)
            return false
        }
        usleep(120_000)  // the box looks the path up before Return means it
        guard pathField(ofApp: dialog.pid) != nil, press(kVK_Enter, [], app: dialog.pid) else { return false }
        return wait(1) { pathField(ofApp: dialog.pid) == nil }
    }

    private static let kVK_G: CGKeyCode = 5, kVK_Enter: CGKeyCode = 36, kVK_Esc: CGKeyCode = 53

    /// The text field of the Go to Folder box, but only while it has the keyboard.
    private static func pathField(ofApp pid: pid_t) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let focused = value(system, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        return string(element, kAXIdentifierAttribute) == "PathTextField" ? element : nil
    }

    private static func press(_ key: CGKeyCode, _ flags: CGEventFlags, app pid: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return false }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    @discardableResult
    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { return false }
            usleep(20_000)
        }
        return true
    }
}

/// Shows one bar, in the dialog of the frontmost app.
@MainActor
final class DialogController {
    private let bridge = DialogBridge()
    private let bar = BarPanel(finderWindowID: -1)
    private var dialog: FileDialog?
    private var reading = false
    private var going = false
    private var lastRead = Date.distantPast
    /// Windows of the frontmost app. A dialog is a new window, so the app is only asked when these change.
    private var knownWindows = Set<Int>()
    private var lookUntil = Date.distantPast
    /// The folder the bar went to last, for when the dialog itself does not say (an empty folder).
    private var lastTarget = ""

    var onAction: ((FolderAction, String) -> Void)?
    /// Called when a dialog's bar appears or goes.
    var onChange: (() -> Void)?

    var isShowing: Bool { bar.isVisible }
    var isEditing: Bool { bar.isEditing }

    func start() {
        bar.onSubmit = { [weak self] _, text in self?.submit(text) }
        bar.onNavigate = { [weak self] _, path in self?.go(to: path) }
        bar.onAction = { [weak self] _, action, path in self?.onAction?(action, path) }
        bar.onEditingEnded = { [weak self] in self?.layout() }
        if !DialogBridge.allowed { DialogBridge.askForPermission() }
        tick()
    }

    func focus() { bar.beginEditing() }

    private func tick() {
        update()
        after(dialog == nil ? 0.25 : 1.0 / 20) { [weak self] in self?.tick() }
    }

    private func update() {
        guard DialogBridge.allowed, let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return forget() }
        let pid = app.processIdentifier
        if let dialog, dialog.pid != pid { forget() }
        guard !reading, !going else { return }
        if dialog == nil {
            let windows = windowIDs(of: pid)
            if windows != knownWindows {
                knownWindows = windows
                lookUntil = Date().addingTimeInterval(2)  // the dialog fills in a moment after its window opens
            }
            guard Date() < lookUntil else { return }
        }
        reading = true
        let known = dialog, full = known == nil || Date().timeIntervalSince(lastRead) > 0.3
        if full { lastRead = Date() }
        bridge.queue.async { [weak self] in
            var found = known
            if full { found = DialogBridge.dialog(ofApp: pid) } else if let frame = known.flatMap(DialogBridge.frame(of:)) { found?.frame = frame } else { found = nil }
            let result = found
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(result, app: pid) } }
        }
    }

    private func apply(_ found: FileDialog?, app pid: pid_t) {
        reading = false
        guard !going, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        guard var found else { return forget() }
        if found.path.isEmpty, !lastTarget.isEmpty, found.folderName == FileManager.default.displayName(atPath: lastTarget) { found.path = lastTarget }
        dialog = found
        layout()
    }

    private func forget() {
        guard dialog != nil || bar.isVisible else { return }
        dialog = nil
        lastTarget = ""
        knownWindows = []
        if bar.isEditing { bar.endEditing(revert: true) }
        bar.orderOut(nil)
        onChange?()
    }

    private func layout() {
        guard let dialog else { return }
        if !bar.isEditing { bar.update(path: dialog.path) }
        let rect = dialog.barOffset.offsetBy(dx: dialog.frame.minX, dy: dialog.frame.minY)
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let frame = NSRect(x: rect.minX, y: screenHeight - rect.maxY, width: rect.width, height: rect.height)
        if bar.frame != frame { bar.setFrame(frame, display: true) }
        // dialogs can sit at the level of modal panels
        if bar.level != Self.level { bar.level = Self.level }
        if !bar.isVisible {
            bar.orderFront(nil)
            onChange?()
        }
    }

    private static let level = NSWindow.Level(rawValue: NSWindow.Level.modalPanel.rawValue + 1)

    private func windowIDs(of pid: pid_t) -> Set<Int> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid }.compactMap { $0[kCGWindowNumber as String] as? Int })
    }

    private func submit(_ text: String) {
        guard let path = PathResolver.existingPath(from: text, relativeTo: bar.path) else { return bar.rejectInput() }
        go(to: path)
    }

    /// A folder, or a file, which the dialog then selects.
    private func go(to path: String) {
        guard let dialog, !going else { return }
        going = true
        // the keyboard goes back to the dialog first; the bar comes back once the dialog has moved
        if bar.isEditing { bar.endEditing(revert: false) }
        bar.orderOut(nil)
        History.add(path)
        bridge.go(to: path, in: dialog) { [weak self] ok in
            guard let self else { return }
            self.going = false
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            if ok { self.lastTarget = isDirectory.boolValue ? path : (path as NSString).deletingLastPathComponent } else { NSSound.beep() }
            self.lastRead = .distantPast
            self.update()
        }
    }
}
