import AppKit

/// The menu items for the hooks: show exactly what changes in `~/.claude/settings.json`, and only then write it.
enum HookSetup {
    static func offer() {
        let alert = NSAlert()
        alert.messageText = "Answer Claude's questions from the island?"
        alert.informativeText = """
        Session Deck adds two hooks to ~/.claude/settings.json. Claude Code then sends permission requests and \
        multiple-choice questions to Session Deck, and you answer them in the island. When Session Deck is not \
        running, nothing changes: Claude Code asks in the terminal as before. The current file is kept as \
        settings.json.session-deck-backup.

        \(HookInstaller.preview)
        """
        alert.addButton(withTitle: "Add hooks")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        report(HookInstaller.install(), done: "Hooks added. New Claude Code sessions use them; running ones need a restart.")
    }

    static func remove() {
        report(HookInstaller.uninstall(), done: "Hooks removed.")
    }

    private static func report(_ error: String?, done: String) {
        let alert = NSAlert()
        alert.messageText = error == nil ? done : "Could not change settings.json"
        alert.informativeText = error ?? ""
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
