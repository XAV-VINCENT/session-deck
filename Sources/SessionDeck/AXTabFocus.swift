import ApplicationServices
import AppKit

/// Picks a tab in a terminal that has no scripting of its own (Warp, editors) through the Accessibility tree:
/// finds the element whose text names the session and presses it. Needs the Accessibility permission, and
/// only presses when exactly one element matches, so it never lands on a look-alike tab.
enum AXTabFocus {
    private struct Node {
        let element: AXUIElement
        let role: String
        let text: [String]
    }

    static func isTrusted(prompt: Bool) -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }

    /// Presses the tab that names the session. `hints` go from the most to the least specific (the session title,
    /// then its project). Returns false when nothing was pressed.
    @discardableResult
    static func focusTab(of pid: pid_t, hints: [String]) -> Bool {
        guard isTrusted(prompt: true) else {
            deckLog("tab focus: Accessibility is not allowed for Session Deck (System Settings > Privacy & Security > Accessibility)")
            return false
        }
        let nodes = walk(AXUIElementCreateApplication(pid))
        for hint in hints.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) where hint.count >= 3 {
            let matches = nodes.filter { node in !node.role.hasPrefix("AXMenu") && node.role != "AXTextArea" && node.text.contains { $0.lowercased().contains(hint) } && pressable(node.element) != nil }
            let targets = Set(matches.compactMap { pressable($0.element) }.map { CFHash($0) })
            deckLog("tab focus: \"\(hint)\" matches \(matches.count) element(s), \(targets.count) distinct")
            guard targets.count == 1, let target = matches.compactMap({ pressable($0.element) }).first else { continue }
            let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
            deckLog("tab focus: pressed (\(result == .success ? "ok" : "error \(result.rawValue)"))")
            if let window = attribute(target, kAXWindowAttribute) {
                AXUIElementPerformAction(window as! AXUIElement, kAXRaiseAction as CFString)
            }
            return result == .success
        }
        return false
    }

    /// For apps that show their tabs only through the window title (Warp): walks the tabs with the Tab menu's
    /// "Switch to Next Tab" and stops on the one whose title contains `wanted`. When none does, it steps back
    /// to the tab you were on. Returns whether the tab was found.
    static func cycleToTab(of pid: pid_t, titled wanted: String) -> Bool {
        let wanted = wanted.trimmingCharacters(in: .whitespaces).lowercased()
        guard wanted.count >= 3, isTrusted(prompt: false) else { return false }
        let app = AXUIElementCreateApplication(pid)
        guard let menuBar = attribute(app, kAXMenuBarAttribute) else { return false }
        let items = walk(menuBar as! AXUIElement, limit: 600).filter { $0.role == "AXMenuItem" }
        guard let next = items.first(where: { $0.text.contains("Switch to Next Tab") })?.element,
              let previous = items.first(where: { $0.text.contains("Switch to Previous Tab") })?.element else {
            deckLog("tab focus: no Switch to Next Tab menu item")
            return false
        }
        func title() -> String? {
            (attribute(app, kAXFocusedWindowAttribute) as! AXUIElement?).flatMap { attribute($0, kAXTitleAttribute) as? String }?.lowercased()
        }
        /// Presses and waits for the window title to change (a tab with the same title never changes it).
        func step(_ item: AXUIElement, from old: String) -> String {
            AXUIElementPerformAction(item, kAXPressAction as CFString)
            for _ in 0..<8 {
                usleep(40_000)
                if let now = title(), now != old { return now }
            }
            return old
        }
        guard var current = title() else { return false }
        if current.contains(wanted) { return true }
        var seen = [current]
        for _ in 0..<40 {
            current = step(next, from: current)
            seen.append(current)
            if current.contains(wanted) {
                deckLog("tab focus: found after \(seen.count - 1) step(s)")
                return true
            }
            // The first four titles came round again: every tab has been seen, and we are 3 tabs past the start.
            let n = seen.count
            if n >= 5, Array(seen[(n - 4)...]) == Array(seen[0..<4]) {
                var back = 3 % (n - 4)
                while back > 0 { current = step(previous, from: current); back -= 1 }
                deckLog("tab focus: no tab titled \"\(wanted)\" among \(n - 4)")
                return false
            }
        }
        for _ in 0..<(seen.count - 1) { current = step(previous, from: current) }
        deckLog("tab focus: gave up looking for \"\(wanted)\"")
        return false
    }

    /// The tree as text, for finding out what an app exposes: `SessionDeck --dump-ax <bundle id>`.
    static func dump(pid: pid_t) -> String {
        walk(AXUIElementCreateApplication(pid), limit: 4000).map { node in
            "\(node.role) \(pressable(node.element) == nil ? "" : "[press] ")\(node.text.joined(separator: " | "))"
        }.joined(separator: "\n")
    }

    // MARK: - Tree

    /// Elements with some text, depth first.
    private static func walk(_ root: AXUIElement, limit: Int = 3000) -> [Node] {
        var result: [Node] = []
        var seen = 0
        func visit(_ element: AXUIElement, depth: Int) {
            guard depth < 14, seen < limit else { return }
            seen += 1
            let texts = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute, kAXLabelValueAttribute]
                .compactMap { attribute(element, $0) as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !texts.isEmpty {
                result.append(Node(element: element, role: attribute(element, kAXRoleAttribute) as? String ?? "?", text: texts))
            }
            for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                visit(child, depth: depth + 1)
            }
        }
        visit(root, depth: 0)
        return result
    }

    /// The element itself, or the closest parent (up to three levels) that can be pressed.
    private static func pressable(_ element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<4 {
            guard let candidate = current else { return nil }
            var actions: CFArray?
            if AXUIElementCopyActionNames(candidate, &actions) == .success,
               (actions as? [String])?.contains(kAXPressAction as String) == true { return candidate }
            current = attribute(candidate, kAXParentAttribute) as! AXUIElement?
        }
        return nil
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
