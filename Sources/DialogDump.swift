import AppKit
import ApplicationServices

/// `open -n FinderPathBar.app --args --dump-dialogs <file> [pid]` writes what macOS exposes about the windows of
/// an app (the frontmost one by default). For finding out why the bar does not show up in some Open or Save dialog.
enum DialogDump {
    static func runIfAsked() {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--dump-dialogs"), arguments.count > flag + 1 else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        var out = "trusted \(AXIsProcessTrustedWithOptions(options))\n"
        let pid = arguments.count > flag + 2 ? pid_t(arguments[flag + 2]) : NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let pid {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            for w in windows where (w["kCGWindowLayer"] as? Int ?? 99) < 25 {
                out += "CG \(w["kCGWindowNumber"] ?? "") \(w["kCGWindowOwnerName"] ?? "") pid \(w["kCGWindowOwnerPID"] ?? "") layer \(w["kCGWindowLayer"] ?? "") \((w["kCGWindowBounds"] as? [String: Any])?.map { "\($0)=\($1)" }.sorted() ?? [])\n"
            }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 2)
            var budget = 700
            for window in value(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] { dump(window, 0, &budget, &out) }
        }
        try? out.write(toFile: arguments[flag + 1], atomically: true, encoding: .utf8)
        exit(0)
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func dump(_ element: AXUIElement, _ depth: Int, _ budget: inout Int, _ out: inout String) {
        guard depth < 18, budget > 0 else { return }
        budget -= 1
        out += String(repeating: " ", count: depth) + (value(element, kAXRoleAttribute) as? String ?? "?")
        for name in ["AXSubrole", "AXIdentifier", "AXTitle", "AXDescription", "AXValue", "AXURL", "AXDocument", "AXFilename", "AXSelected", "AXFocused"] {
            if let v = value(element, name) {
                let text = "\(v)".replacingOccurrences(of: "\n", with: " ")
                if !text.isEmpty, text != "0" { out += " \(name)=\(text.prefix(110))" }
            }
        }
        if let p = value(element, kAXPositionAttribute), let s = value(element, kAXSizeAttribute) {
            var point = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(p as! AXValue, .cgPoint, &point)
            AXValueGetValue(s as! AXValue, .cgSize, &size)
            out += " @\(Int(point.x)),\(Int(point.y)) \(Int(size.width))x\(Int(size.height))"
        }
        out += "\n"
        for child in (value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(10) { dump(child, depth + 1, &budget, &out) }
    }
}
