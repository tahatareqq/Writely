import AppKit
import ApplicationServices

/// Thin, typed wrappers over the Accessibility C API.
enum AX {
    /// What System Settings calls the permission live checking needs. Newer macOS
    /// renamed the list from "Accessibility" to "Device Control and Data Access".
    static var permissionName: String {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? "Device Control and Data Access" : "Accessibility"
    }
    static var permissionPath: String { "System Settings → Privacy & Security → \(permissionName)" }

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? { attribute(element, name) }
    static func bool(_ element: AXUIElement, _ name: String) -> Bool? { attribute(element, name) }

    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func focusedElement(ofApp pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.4)
        return element(app, kAXFocusedUIElementAttribute)
    }

    static func value(_ element: AXUIElement) -> String? { string(element, kAXValueAttribute) }

    static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    static func selectedRange(_ element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location != kCFNotFound else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    @discardableResult
    static func setSelectedRange(_ element: AXUIElement, _ range: NSRange) -> Bool {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &cfRange) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    /// Screen rect (AppKit coordinates, bottom-left origin) of a text range.
    static func bounds(of range: NSRange, in element: AXUIElement) -> CGRect? {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let parameter = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect), !rect.isNull, rect.width > 0 || rect.height > 0 else { return nil }
        return toAppKit(rect)
    }

    /// Frame of the element itself (AppKit coordinates).
    static func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?, sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return toAppKit(CGRect(origin: point, size: size))
    }

    /// AX uses a top-left origin on the primary display; AppKit uses bottom-left.
    static func toAppKit(_ rect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXTextView"]

    /// Is this a field someone writes prose in (not a password, search, URL or code box)?
    static func isWritableTextField(_ element: AXUIElement) -> Bool {
        let role = string(element, kAXRoleAttribute) ?? ""
        let subrole = string(element, kAXSubroleAttribute) ?? ""
        if subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField" { return false }
        if subrole == "AXSearchField" || role == "AXSearchField" || role == "AXComboBox" { return false }
        let editable = textRoles.contains(role) || bool(element, "AXEditable") == true
        guard editable, value(element) != nil else { return false }

        let labels = [kAXDescriptionAttribute, kAXTitleAttribute, kAXPlaceholderValueAttribute, kAXIdentifierAttribute, kAXHelpAttribute]
            .compactMap { string(element, $0) }
            .joined(separator: " ")
            .lowercased()
        let skip = ["search", "address", "url", "password", "file name", "filename", "save as", "rename", "omnibox", "find", "terminal", "console", "code editor"]
        if skip.contains(where: labels.contains) { return false }
        return true
    }

    static func isSingleLine(_ element: AXUIElement) -> Bool {
        string(element, kAXRoleAttribute) == "AXTextField"
    }

    // MARK: - Writing

    /// Replace a range of text in another app. Tries the gentle methods first
    /// and verifies each one, because many apps report success but ignore it.
    @MainActor
    static func replace(range: NSRange, in element: AXUIElement, expectedOriginal: String, with replacement: String) -> Bool {
        guard let current = value(element) else { return false }
        let ns = current as NSString
        guard NSMaxRange(range) <= ns.length, ns.substring(with: range) == expectedOriginal else { return false }
        let expected = ns.replacingCharacters(in: range, with: replacement)

        // 1. Select the range and insert over it (keeps undo in most apps).
        if setSelectedRange(element, range),
           AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, replacement as CFString) == .success {
            if value(element) == expected { return true }
            usleep(60_000) // some apps apply the edit a moment later
            if value(element) == expected { return true }
        }
        // 2. Replace the whole value.
        if isSettable(element, kAXValueAttribute),
           value(element) == current,
           AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, expected as CFString) == .success,
           value(element) == expected {
            setSelectedRange(element, NSRange(location: range.location + (replacement as NSString).length, length: 0))
            return true
        }
        // 3. Select and paste (Electron / web views). The target app is still frontmost.
        if value(element) == current, setSelectedRange(element, range) {
            pasteRestoringClipboard(replacement)
            return true
        }
        return false
    }

    @MainActor
    static func pasteRestoringClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        } ?? []
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            pasteboard.clearContents()
            if !saved.isEmpty { pasteboard.writeObjects(saved) }
        }
    }
}
