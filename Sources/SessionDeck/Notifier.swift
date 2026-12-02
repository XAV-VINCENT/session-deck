import AppKit
import Security
import UserNotifications

/// macOS notifications for the two transitions the store already watches: a session that stopped running,
/// and one that started waiting for an answer.
///
/// The notch banner covers the same two events, but only for six seconds and only if you are looking at
/// that screen. These survive a full-screen app, another Space, and being away from the desk; they make a
/// sound and stay in Notification Centre until dismissed.
enum Notifier {
    enum Kind {
        case finished
        case needsYou

        var label: String { self == .finished ? "Finished" : "Needs you" }
        var suffix: String { self == .finished ? "finished" : "needs-you" }
        /// Its key under `sounds` in config.json and in the saved menu choice.
        var configKey: String { self == .finished ? "finished" : "needsYou" }
        /// Two sounds, because "it finished" and "it needs you" deserve different reactions.
        var defaultSound: String { self == .finished ? "Glass" : "Submarine" }
    }

    /// `UNUserNotificationCenter.current()` traps in a process with no bundle, which is how the binary runs
    /// straight out of `.build` (`--dump`, `--selftest-notch`). Everything here is a no-op there.
    static var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    private static let delegate = NotificationDelegate()

    // MARK: - A durable entry without a signature

    /// How long without a keypress or a mouse move counts as away from the desk.
    static let awaySeconds: Double = 60

    /// The notch banner lasts six seconds and leaves nothing behind, so an alert that fires while nobody
    /// is looking is simply lost, which is the whole reason to want Notification Centre. This app cannot
    /// register with it unsigned, but `osascript` is Apple-signed and will post on our behalf. The entry
    /// is attributed to Script Editor and does nothing when clicked, so it stands in for the banner when
    /// the banner would have gone unseen, rather than replacing it. At the desk the banner already said
    /// it, and a second one in the corner is just noise.
    static func isAway(idleSeconds: Double, screenLocked: Bool) -> Bool {
        screenLocked || idleSeconds >= awaySeconds
    }

    /// Seconds since the last human input. Asked per event type, because `CGEventType` cannot be built
    /// from the catch-all "any input" constant in Swift: it is not one of the enum's cases.
    static var secondsIdle: Double {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .flagsChanged, .scrollWheel]
        return types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
    }

    /// You are reading it: its Claude window is in front, it is the session open there, and you are at the
    /// desk. An alert would only repeat what is on screen. Walk away (locked, or a quiet minute) and it alerts.
    /// Terminal sessions never qualify: the deck can tell their terminal is in front, but not which tab.
    /// Known gap: Claude stamps only Code sessions, so on its Chat tab or a new-session screen the last Code
    /// session you opened still counts as open, and its alert is skipped.
    static func isWatching(isOpen: Bool, instancePid: pid_t?, frontPid: pid_t?, away: Bool) -> Bool {
        isOpen && instancePid != nil && instancePid == frontPid && !away
    }

    static var screenIsLocked: Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return info["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Separate from the posting so the test can prove the text never reaches the script source.
    /// Everything a human wrote goes after `--`, where AppleScript reads it as data through `argv`.
    /// Interpolating a session title into the script instead is a syntax error the first time one holds
    /// a quote, and an injected command the first time one is written to be.
    static func osascriptArguments(title: String, subtitle: String, body: String) -> [String] {
        [
            "-e", "on run argv",
            "-e", "display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)",
            "-e", "end run",
            "--", title, subtitle, body,
        ]
    }

    /// Built but not started, so the test can run it and read its status while nothing in the app waits.
    static func osascriptProcess(title: String, subtitle: String, body: String) -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = osascriptArguments(title: title, subtitle: subtitle, body: body)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        return proc
    }

    /// The caller is `publish()`, on the main thread, in the middle of a scan. Waiting for a process to
    /// exit there stalls the interface for as long as osascript takes to start, so the status is read in
    /// the termination handler instead, which is the only place it is known once nothing blocks.
    static func postThroughOSAScript(title: String, subtitle: String, body: String) {
        let proc = osascriptProcess(title: title, subtitle: subtitle, body: body)
        proc.terminationHandler = { finished in
            guard finished.terminationStatus != 0 else { return }
            DispatchQueue.main.async {
                deckLog("borrowed entry refused: osascript exited \(finished.terminationStatus)")
            }
        }
        do { try proc.run() } catch {
            deckLog("borrowed entry failed to run: \(error.localizedDescription)")
        }
    }

    /// No Team ID means ad-hoc or unsigned, and the notification daemon will not register such an app:
    /// `requestAuthorization` comes back "Notifications are not allowed for this application". Worth knowing
    /// up front, so the app stops asking every launch and says plainly which half of this feature it has.
    static let isAdHocSigned: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return true }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return true }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return true }
        return dict[kSecCodeInfoTeamIdentifier as String] == nil
    }()

    /// Set once the system answers. False until then, and false for good when it refuses, which is what an
    /// ad-hoc signed app gets ("Notifications are not allowed for this application"), so the sound below is
    /// the whole notification on an unsigned build, and steps aside the moment the app is signed properly.
    private(set) static var systemNotificationsWork = false

    /// Heard, not seen: the banner needs the right screen, and the point is the times you are not looking.
    /// A signed build leaves it to the notification, which carries the same sound (`notificationSound`).
    static func sound(_ name: String) {
        guard !systemNotificationsWork else { return }
        AlertSound.play(name)
    }

    /// The picked sound rides on the notification itself, so Focus and the app's sound switch in System
    /// Settings still silence it. A notification asks for its sound by file name.
    static func notificationSound(_ name: String) -> UNNotificationSound? {
        guard name != AlertSound.silent else { return nil }
        guard let file = AlertSound.files[name] else { return .default }
        return UNNotificationSound(named: UNNotificationSoundName(file))
    }

    /// Called once at launch. The first call shows the system's "allow notifications?" prompt; later calls
    /// return the standing answer without asking again.
    static func start(onOpen: @escaping (String) -> Void) {
        guard isAvailable else {
            deckLog("notifications unavailable: not running from an app bundle")
            return
        }
        delegate.onOpen = onOpen
        guard !isAdHocSigned else {
            // Asking anyway only logs the same refusal on every launch and leaves a denial on record.
            deckLog("system notifications need a signed build (this one is ad-hoc); using the banner and a sound")
            return
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            systemNotificationsWork = granted
            deckLog("notifications \(granted ? "allowed" : "refused")\(error.map { ": \($0.localizedDescription)" } ?? "")")
        }
    }

    /// One notification per session per kind: posting again with the same identifier replaces the earlier
    /// one, so a session that flips state repeatedly leaves one entry, not a column of them.
    /// Returns what it did, for the log: the caller adds the banner, which is the one part it owns.
    @discardableResult
    static func post(_ session: Session, instance: Instance?, kind: Kind, sound picked: String) -> String {
        // A name that is not installed (a typo in config.json) plays the kind's own sound, signed or not.
        let name = picked == AlertSound.silent || AlertSound.files[picked] != nil ? picked : kind.defaultSound
        sound(name)
        guard isAvailable else { return "sound" }
        let subtitle = [kind.label, instance?.label, session.project]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let detail = session.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard systemNotificationsWork else {
            guard isAway(idleSeconds: secondsIdle, screenLocked: screenIsLocked) else { return "sound" }
            // Never empty: `display notification ""` posts a blank entry.
            postThroughOSAScript(title: session.title, subtitle: subtitle,
                                 body: detail.isEmpty ? kind.label : detail)
            // Sent, not confirmed: a refusal is logged by the handler, since nothing waits for it here.
            return "sound + borrowed entry sent"
        }
        let content = UNMutableNotificationContent()
        content.title = session.title
        content.subtitle = subtitle
        if !detail.isEmpty { content.body = detail }
        content.sound = notificationSound(name)
        content.threadIdentifier = session.id
        content.userInfo = ["sessionId": session.id]
        let request = UNNotificationRequest(identifier: "\(session.id)#\(kind.suffix)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { deckLog("notification not posted: \(error.localizedDescription)") }
        }
        return "notification"
    }
}

/// The sounds an alert can make, by name: the ones macOS ships, plus any you add to a Sounds folder.
enum AlertSound {
    /// Picked to make no sound at all.
    static let silent = "none"

    /// Where `NSSound(named:)` looks, your own folder first.
    private static let folders = ["~/Library/Sounds", "/Library/Sounds", "/System/Library/Sounds"]
        .map { NSString(string: $0).expandingTildeInPath }
    private static let extensions: Set<String> = ["aiff", "aif", "caf", "wav", "m4a", "mp3"]

    /// Name to file name ("Glass" to "Glass.aiff"). Your own sound wins over a system one of the same name.
    static var files: [String: String] {
        var found: [String: String] = [:]
        for folder in folders.reversed() {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                let url = URL(fileURLWithPath: file)
                guard extensions.contains(url.pathExtension.lowercased()) else { continue }
                found[url.deletingPathExtension().lastPathComponent] = file
            }
        }
        return found
    }

    static var names: [String] { files.keys.sorted() }

    static func play(_ name: String) {
        guard name != silent else { return }
        NSSound(named: name)?.play()
    }
}

extension Session {
    /// The same session in another state. Only the self-test needs it: a scan builds these from disk.
    func withState(_ state: SessionState) -> Session {
        Session(id: id, instanceId: instanceId, title: title, project: project, cwd: cwd, branch: branch,
                lastActivity: lastActivity, detail: detail, state: state, liveStatus: liveStatus,
                isStarred: isStarred, parentId: parentId, pullRequests: pullRequests, group: group, cli: cli)
    }
}

/// Clicking a notification opens its session, the same as clicking its row in the deck.
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    var onOpen: ((String) -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let id = response.notification.request.content.userInfo["sessionId"] as? String {
            DispatchQueue.main.async { [onOpen] in onOpen?(id) }
        }
        completionHandler()
    }

    /// The app is an accessory and never frontmost, but say so explicitly rather than relying on that.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}

extension Notifier {
    /// `SessionDeck --selftest-notify`: posts both kinds and reads Notification Centre back, so a refused
    /// permission or an unregistered bundle fails loudly instead of going quiet in production.
    static func runSelfTest() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var failures = 0
        func expect(_ label: String, _ ok: Bool, _ info: String = "") {
            if !ok { failures += 1 }
            print("\(ok ? "PASS" : "FAIL") \(label)\(info.isEmpty ? "" : ": \(info)")")
        }
        guard isAvailable else {
            print("FAIL not running from an app bundle: run ~/Applications/Session Deck.app/Contents/MacOS/SessionDeck --selftest-notify")
            exit(1)
        }
        // Half of this needs a signature; the transition wiring never does, so check that first and
        // separately: an unsigned build must still be told when a session finishes or asks for something.
        let demo = Store(demo: true)
        let base = DemoData.snapshot()
        guard let subject = base.sessions.first(where: { $0.state == .running }) else {
            print("FAIL demo data has no running session"); exit(1)
        }
        func snapshot(_ state: SessionState) -> Snapshot {
            var copy = base
            copy.sessions = base.sessions.map { $0.id == subject.id ? $0.withState(state) : $0 }
            copy.scannedAt = Date()
            return copy
        }
        var seen: [(String, Kind)] = []
        demo.onTransition = { session, kind in seen.append((session.id, kind)) }
        // One state per scan, so a hold that lasts a scan is visible. The alerts come back as the
        // strings a reader can check against the state sequence: "needs-you", "finished", or none.
        func check(_ label: String, _ states: [SessionState], _ want: String) {
            seen = []
            demo.replay(states.map(snapshot))
            let got = seen.map { $0.1.suffix }.joined(separator: ",")
            let mine = seen.allSatisfy { $0.0 == subject.id }
            expect(label, got == want && mine, got.isEmpty ? "nothing fired" : got)
        }
        check("a run that ends reports finished, one scan later", [.running, .done, .done], "finished")
        // The regression: these two arrive on separate scans, and alerting on each gave two sounds.
        check("a run that ends on a question reports only needs-you", [.running, .done, .needsYou], "needs-you")
        check("a question is never held back", [.running, .needsYou], "needs-you")
        check("a run that pauses and resumes reports nothing", [.running, .done, .running], "")
        check("a session that did not move reports nothing", [.idle, .idle], "")
        let defaults = [Kind.finished, .needsYou].map(\.defaultSound)
        expect("both default sounds are found by name",
               defaults.allSatisfy { AlertSound.files[$0] != nil && NSSound(named: $0) != nil },
               defaults.map { "\($0) -> \(AlertSound.files[$0] ?? "missing")" }.joined(separator: ", "))
        let picks = [Store.sound(for: .finished, config: nil, picked: [:]),
                     Store.sound(for: .needsYou, config: nil, picked: ["needsYou": "Ping"]),
                     Store.sound(for: .needsYou, config: ["needsYou": "Hero"], picked: ["needsYou": "Ping"])]
        expect("a picked sound beats the default, and config.json beats both", picks == ["Glass", "Ping", "Hero"],
               "nothing picked, menu Ping, config Hero over menu Ping -> " + picks.joined(separator: ", "))
        expect("None makes no sound on the notification", notificationSound(AlertSound.silent) == nil)

        // A session title is whatever someone typed at Claude, so it reaches AppleScript as data or not
        // at all. This title carries the two things that break an interpolated script (a
        // quote and a backslash) and a command to run if the quoting ever fails open.
        let hostile = #"He said "hi" \ then: quit application "Finder""#
        let args = osascriptArguments(title: hostile, subtitle: "Needs you", body: hostile)
        let fragments = args.indices.filter { args[$0] == "-e" && $0 + 1 < args.count }.map { args[$0 + 1] }
        let data = args.firstIndex(of: "--").map { Array(args[($0 + 1)...]) } ?? []
        expect("a hostile title never reaches the script source",
               fragments.allSatisfy { !$0.contains("quit application") } && data.contains(hostile),
               "\(fragments.count) script fragments, \(data.count) arguments after --")
        // Both report what happened rather than what should have: a FAIL whose evidence line reads like
        // a PASS is the same trap in miniature.
        let probe = osascriptProcess(title: "Session Deck self-test", subtitle: "Needs you", body: hostile)
        try? probe.run()
        probe.waitUntilExit()
        let posted = probe.terminationStatus == 0
        expect("the borrowed entry posts, hostile text and all", posted,
               posted ? "osascript exited 0" : "osascript would not run the script")
        let gate = [isAway(idleSeconds: 0, screenLocked: false),
                    isAway(idleSeconds: awaySeconds - 1, screenLocked: false),
                    isAway(idleSeconds: awaySeconds, screenLocked: false),
                    isAway(idleSeconds: 0, screenLocked: true)]
        // config.json outranks the menu toggle, and neither value is a default the other can smuggle in.
        let precedence = [Store.alertsOn(config: nil, toggle: false), Store.alertsOn(config: nil, toggle: true),
                          Store.alertsOn(config: false, toggle: true), Store.alertsOn(config: true, toggle: false)]
        expect("config.json outranks the menu toggle", precedence == [false, true, false, true],
               "toggle alone off/on, then config false over toggle on, config true over toggle off -> "
                   + precedence.map { $0 ? "on" : "off" }.joined(separator: ", "))
        let watching = [isWatching(isOpen: true, instancePid: 10, frontPid: 10, away: false),
                        isWatching(isOpen: false, instancePid: 10, frontPid: 10, away: false),
                        isWatching(isOpen: true, instancePid: 10, frontPid: 11, away: false),
                        isWatching(isOpen: true, instancePid: 10, frontPid: 10, away: true),
                        isWatching(isOpen: true, instancePid: nil, frontPid: nil, away: false)]
        expect("an alert is skipped only for the open session of the window in front, with you at the desk",
               watching == [true, false, false, false, false],
               "open+front+here, another session open, another app in front, away, no process -> "
                   + watching.map { $0 ? "skip" : "alert" }.joined(separator: ", "))
        expect("away means a locked screen or a quiet minute", gate == [false, false, true, true],
               "0 s, 59 s, 60 s, locked -> " + gate.map { $0 ? "away" : "here" }.joined(separator: ", "))
        expect("the idle clock reads", secondsIdle >= 0 && secondsIdle.isFinite,
               String(format: "%.0f s since the last keypress or mouse move", secondsIdle))

        guard !isAdHocSigned else {
            print("SKIP system notifications: this build is ad-hoc signed, which the notification daemon")
            print("SKIP   will not register. Alerts are the banner and a sound, plus an entry borrowed")
            print("SKIP   through osascript while you are away from the desk. Sign it with a Developer ID")
            print("SKIP   for entries of this app's own, at any time, that open the session when clicked.")
            print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        let sample = base.sessions
        guard let finished = sample.first(where: { $0.state == .done }),
              let waiting = sample.first(where: { $0.state == .needsYou }) else {
            print("FAIL demo data has no done/needs-you session to post")
            exit(1)
        }
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            DispatchQueue.main.async {
                expect("permission granted", granted, error?.localizedDescription ?? "")
                center.getNotificationSettings { settings in
                    DispatchQueue.main.async {
                        expect("notifications are enabled for this app",
                               settings.authorizationStatus == .authorized,
                               "\(settings.authorizationStatus.rawValue == 2 ? "authorized" : "status \(settings.authorizationStatus.rawValue)")")
                        // What `start` does in the app. Without it `post` takes the unsigned path: it plays
                        // the sound itself and posts nothing, and the two checks below fail.
                        systemNotificationsWork = granted
                        // Your own sounds, four seconds apart, so a person listening can tell them apart.
                        let sounds = (finished: demo.sound(for: .finished), needsYou: demo.sound(for: .needsYou))
                        print("INFO finished notification, sound \(sounds.finished)")
                        post(finished, instance: nil, kind: .finished, sound: sounds.finished)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                            print("INFO needs-you notification, sound \(sounds.needsYou)")
                            post(waiting, instance: nil, kind: .needsYou, sound: sounds.needsYou)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                            center.getDeliveredNotifications { delivered in
                                DispatchQueue.main.async {
                                    let ids = Set(delivered.map(\.request.identifier))
                                    expect("the finished notification reached Notification Centre",
                                           ids.contains("\(finished.id)#finished"), finished.title)
                                    expect("the needs-you notification reached Notification Centre",
                                           ids.contains("\(waiting.id)#needs-you"), waiting.title)
                                    center.removeDeliveredNotifications(withIdentifiers: [
                                        "\(finished.id)#finished", "\(waiting.id)#needs-you",
                                    ])
                                    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
                                    exit(failures == 0 ? 0 : 1)
                                }
                            }
                        }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            print("FAIL timed out waiting for Notification Centre")
            exit(1)
        }
        app.run()
    }
}
