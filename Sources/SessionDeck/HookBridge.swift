import Foundation

/// A question Claude Code is waiting on, received from a hook: a permission request, or the questions
/// of the `AskUserQuestion` tool. Answering sends the hook's reply, so the terminal prompt is skipped.
struct PendingPrompt: Identifiable, Equatable {
    struct Option: Equatable {
        let label: String
        let detail: String?
    }

    struct Question: Equatable {
        let text: String
        let header: String?
        let options: [Option]
        let multiSelect: Bool
    }

    struct Line: Equatable {
        enum Op { case context, add, remove }
        let op: Op
        let text: String
    }

    enum Kind: Equatable {
        /// `target` is a file path or the first line of a command; `lines` its diff, or the command itself.
        case permission(tool: String, target: String, lines: [Line])
        case questions([Question])
    }

    let id: String
    let sessionId: String
    let cwd: String
    let kind: Kind
    /// The tool being gated and where Claude Code writes this session's transcript: between them they say
    /// whether the call has already been decided somewhere else. See `PromptResolution`.
    let tool: String
    let transcriptPath: String?
    /// The session that asked, filled in by the store. The payload names its session only by Claude Code's
    /// own id, and one project holds many sessions, so without this a card cannot say who is asking.
    var sessionTitle: String? = nil
    /// Event name and the tool input, kept to build the reply.
    let event: String
    let toolInput: Data
    let receivedAt: Date

    var project: String { URL(fileURLWithPath: cwd).lastPathComponent }

    var added: Int { lineCount(.add) }
    var removed: Int { lineCount(.remove) }

    private func lineCount(_ op: Line.Op) -> Int {
        guard case .permission(_, _, let lines) = kind else { return 0 }
        return lines.filter { $0.op == op }.count
    }

    /// nil for events the island should not ask about.
    static func parse(_ json: [String: Any]) -> PendingPrompt? {
        guard let event = json["hook_event_name"] as? String,
              let tool = json["tool_name"] as? String,
              let sessionId = json["session_id"] as? String,
              let input = json["tool_input"] as? [String: Any],
              let inputData = try? JSONSerialization.data(withJSONObject: input) else { return nil }
        let kind: Kind
        if tool == "AskUserQuestion" {
            // Answered from the PreToolUse hook; the permission event for it is left to the terminal.
            guard event == "PreToolUse" else { return nil }
            let questions = (input["questions"] as? [[String: Any]] ?? []).compactMap { raw -> Question? in
                guard let text = raw["question"] as? String else { return nil }
                let options = (raw["options"] as? [[String: Any]] ?? []).compactMap { option -> Option? in
                    guard let label = option["label"] as? String else { return nil }
                    return Option(label: label, detail: option["description"] as? String)
                }
                return Question(text: text, header: raw["header"] as? String, options: options, multiSelect: raw["multiSelect"] as? Bool ?? false)
            }
            guard !questions.isEmpty, questions.allSatisfy({ !$0.options.isEmpty }) else { return nil }
            kind = .questions(questions)
        } else {
            guard event == "PermissionRequest" else { return nil }
            kind = describe(tool: tool, input: input)
        }
        return PendingPrompt(
            id: UUID().uuidString,
            sessionId: sessionId,
            cwd: json["cwd"] as? String ?? "",
            kind: kind,
            tool: tool,
            transcriptPath: json["transcript_path"] as? String,
            event: event,
            toolInput: inputData,
            receivedAt: Date()
        )
    }

    private static func describe(tool: String, input: [String: Any]) -> Kind {
        func lines(_ text: String?, _ op: Line.Op) -> [Line] {
            (text ?? "").split(separator: "\n", omittingEmptySubsequences: false).prefix(60).map { Line(op: op, text: String($0)) }
        }
        let path = input["file_path"] as? String ?? input["path"] as? String ?? input["notebook_path"] as? String
        switch tool {
        case "Edit":
            return .permission(tool: tool, target: path ?? "", lines: lines(input["old_string"] as? String, .remove) + lines(input["new_string"] as? String, .add))
        case "MultiEdit":
            let edits = input["edits"] as? [[String: Any]] ?? []
            let all = edits.flatMap { lines($0["old_string"] as? String, .remove) + lines($0["new_string"] as? String, .add) }
            return .permission(tool: tool, target: path ?? "", lines: all)
        case "Write":
            return .permission(tool: tool, target: path ?? "", lines: lines(input["content"] as? String, .add))
        case "Bash":
            let command = input["command"] as? String ?? ""
            return .permission(tool: tool, target: command.split(separator: "\n").first.map(String.init) ?? "", lines: lines(command, .context))
        case "ExitPlanMode":
            return .permission(tool: "Plan", target: "Ready to code?", lines: lines(input["plan"] as? String, .context))
        default:
            let summary = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return .permission(tool: tool, target: path ?? "", lines: lines(summary, .context))
        }
    }

    // MARK: - Replies

    /// What the hook prints for a decision. `nil` means "no opinion": Claude Code shows its own prompt.
    func permissionReply(allow: Bool) -> Data? {
        var decision: [String: Any] = ["behavior": allow ? "allow" : "deny"]
        if !allow {
            decision["message"] = "Denied from Session Deck"
            decision["interrupt"] = false
        }
        return Self.encode(["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]])
    }

    /// `answers` maps each question's text to the chosen label (labels joined by commas for multi-select).
    func answerReply(_ answers: [String: String]) -> Data? {
        guard var input = (try? JSONSerialization.jsonObject(with: toolInput)) as? [String: Any] else { return nil }
        input["answers"] = answers
        return Self.encode(["hookSpecificOutput": [
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "updatedInput": input,
        ]])
    }

    private static func encode(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }
}

/// Listens on a unix socket for the `--hook` client that Claude Code runs, holds each request open while
/// the user answers in the island, and writes the answer back. When the client goes away (the user answered
/// in the terminal instead, or Claude Code gave up), the request is dropped.
final class HookBridge {
    /// `SESSION_DECK_HOOK_SOCKET` moves it, for the self-test.
    static var socketURL: URL {
        if let override = ProcessInfo.processInfo.environment["SESSION_DECK_HOOK_SOCKET"] { return URL(fileURLWithPath: override) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SessionDeck/hook.sock")
    }

    /// Called on the main thread whenever the pending list changes.
    var onChange: (([PendingPrompt]) -> Void)?
    private(set) var prompts: [PendingPrompt] = []

    private final class Waiter {
        private let lock = NSLock()
        private var reply: Data??

        func finish(with data: Data?) {
            lock.lock(); defer { lock.unlock() }
            if reply == nil { reply = .some(data) }
        }

        func take() -> Data?? {
            lock.lock(); defer { lock.unlock() }
            return reply
        }
    }

    private var waiters: [String: Waiter] = [:]
    private var listener: Int32 = -1

    func start() {
        // A hook that exits while its reply is being written must not take the app down.
        signal(SIGPIPE, SIG_IGN)
        let url = Self.socketURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        unlink(url.path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var address = Self.address(for: url.path) else { return }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            deckLog("hook socket: could not listen on \(url.path)")
            close(fd)
            return
        }
        chmod(url.path, 0o600)
        listener = fd
        Thread.detachNewThread { [weak self] in
            while let self, self.listener >= 0 {
                let client = accept(fd, nil, nil)
                if client < 0 { continue }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                DispatchQueue.global(qos: .userInitiated).async { self.serve(client) }
            }
        }
    }

    /// Answers a prompt: `reply` is what the hook prints; nil lets Claude Code ask in the terminal.
    func answer(_ id: String, reply: Data?) {
        waiters[id]?.finish(with: reply)
        remove(id)
    }

    private func remove(_ id: String) {
        guard prompts.contains(where: { $0.id == id }) else { return }
        prompts.removeAll { $0.id == id }
        onChange?(prompts)
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        guard let line = Self.readLine(from: client, timeout: 10),
              let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let prompt = PendingPrompt.parse(json) else {
            _ = write(client, "\n", 1)
            return
        }
        let waiter = Waiter()
        DispatchQueue.main.sync {
            waiters[prompt.id] = waiter
            prompts.append(prompt)
            onChange?(prompts)
        }
        deckLog("hook: \(prompt.event) from session \(prompt.sessionId)")
        var reply: Data?
        while true {
            if let done = waiter.take() {
                reply = done
                break
            }
            var watch = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            if poll(&watch, 1, 200) > 0 {
                var byte: UInt8 = 0
                if read(client, &byte, 1) <= 0 { break } // the hook process is gone
            }
        }
        DispatchQueue.main.async { [self] in
            waiters[prompt.id] = nil
            remove(prompt.id)
        }
        var out = reply ?? Data()
        out.append(10)
        out.withUnsafeBytes { _ = write(client, $0.baseAddress, out.count) }
    }

    private static func address(for path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { return nil }
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { _ = strlcpy($0, path, capacity) }
        }
        return address
    }

    /// One line (up to a newline), or nil on a timeout, a closed socket or more than 4 MB.
    private static func readLine(from fd: Int32, timeout: Int32) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while data.count < 4 << 20 {
            var watch = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&watch, 1, timeout * 1000) > 0 else { return nil }
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { return data.isEmpty ? nil : data }
            if let newline = buffer[0..<count].firstIndex(of: 10) {
                data.append(contentsOf: buffer[0..<newline])
                return data
            }
            data.append(contentsOf: buffer[0..<count])
        }
        return nil
    }

    // MARK: - The hook process

    /// `SessionDeck --hook`: what Claude Code runs. Forwards the hook's JSON to the running app and prints its
    /// reply. Without the app, or on any trouble, it prints nothing and exits 0, so Claude Code asks as usual.
    static func runClient() -> Never {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let object = try? JSONSerialization.jsonObject(with: input),
              var line = try? JSONSerialization.data(withJSONObject: object),
              var address = address(for: socketURL.path) else { exit(0) }
        line.append(10)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard fd >= 0, connected == 0 else { exit(0) }
        let sent = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }
        guard sent == line.count else { exit(0) }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            reply.append(contentsOf: buffer[0..<count])
        }
        if let text = String(data: reply, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            print(text)
        }
        exit(0)
    }
}

/// Adds the two hooks to `~/.claude/settings.json` (after the user agrees to the exact change) and removes them.
enum HookInstaller {
    static var settingsURL: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json") }

    static var command: String {
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return "'\(path.replacingOccurrences(of: "'", with: "'\\''"))' --hook"
    }

    /// The entries this app owns, by event.
    private static var entries: [(event: String, matcher: String)] {
        [("PermissionRequest", ""), ("PreToolUse", "AskUserQuestion")]
    }

    private static func isOurs(_ group: [String: Any]) -> Bool {
        (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String)?.hasSuffix(" --hook") == true && ($0["command"] as? String)?.contains("SessionDeck") == true }
    }

    static func read() -> [String: Any] {
        guard let data = try? Data(contentsOf: settingsURL), let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return json
    }

    static var isInstalled: Bool {
        let hooks = read()["hooks"] as? [String: Any] ?? [:]
        return entries.allSatisfy { entry in (hooks[entry.event] as? [[String: Any]] ?? []).contains(where: isOurs) }
    }

    /// The hooks object that would be written, for the confirmation.
    static var preview: String {
        var hooks: [String: Any] = [:]
        for entry in entries {
            hooks[entry.event] = [["matcher": entry.matcher, "hooks": [["type": "command", "command": command, "timeout": 600]]]]
        }
        let data = try? JSONSerialization.data(withJSONObject: ["hooks": hooks], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// Returns an error message, or nil when done. Keeps the previous file next to it.
    static func install() -> String? {
        update { hooks in
            for entry in entries {
                var groups = (hooks[entry.event] as? [[String: Any]] ?? []).filter { !isOurs($0) }
                groups.append(["matcher": entry.matcher, "hooks": [["type": "command", "command": command, "timeout": 600]]])
                hooks[entry.event] = groups
            }
        }
    }

    static func uninstall() -> String? {
        update { hooks in
            for entry in entries {
                let groups = (hooks[entry.event] as? [[String: Any]] ?? []).filter { !isOurs($0) }
                hooks[entry.event] = groups.isEmpty ? nil : groups
            }
        }
    }

    private static func update(_ change: (inout [String: Any]) -> Void) -> String? {
        var settings = read()
        if FileManager.default.fileExists(atPath: settingsURL.path), settings.isEmpty {
            return "~/.claude/settings.json could not be read as JSON, so it was left alone."
        }
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        change(&hooks)
        settings["hooks"] = hooks.isEmpty ? nil : hooks
        do {
            if FileManager.default.fileExists(atPath: settingsURL.path) {
                let backup = settingsURL.appendingPathExtension("session-deck-backup")
                try? FileManager.default.removeItem(at: backup)
                try FileManager.default.copyItem(at: settingsURL, to: backup)
            }
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: settingsURL, options: .atomic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

extension HookBridge {
    /// Runs the real `--hook` client against a bridge on a temporary socket: a permission request answered
    /// with Allow, a question answered with an option, a hook that goes away, and a request with no app.
    static func runSelfTest() -> Never {
        let socket = NSTemporaryDirectory() + "deck-hook-\(getpid()).sock"
        setenv("SESSION_DECK_HOOK_SOCKET", socket, 1)
        var failures = 0
        func expect(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "ok  " : "FAIL") \(name) \(ok ? "" : detail)")
            if !ok { failures += 1 }
        }
        func client(_ json: String) -> (Process, Pipe) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["--hook"]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try? process.run()
            input.fileHandleForWriting.write(Data(json.utf8))
            try? input.fileHandleForWriting.close()
            return (process, output)
        }
        func text(_ output: Pipe) -> String {
            String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        func waitForPrompt(_ bridge: HookBridge, count: Int) -> Bool {
            for _ in 0..<100 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                if bridge.prompts.count == count { return true }
            }
            return false
        }

        // No app listening: the client prints nothing and exits 0.
        let alone = client(#"{"hook_event_name":"PermissionRequest","session_id":"s0","tool_name":"Bash","tool_input":{"command":"ls"}}"#)
        let aloneOut = text(alone.1)
        alone.0.waitUntilExit()
        expect("no app: silent, exit 0", aloneOut.isEmpty && alone.0.terminationStatus == 0, aloneOut)

        let bridge = HookBridge()
        bridge.start()

        let edit = client(#"{"hook_event_name":"PermissionRequest","session_id":"s1","cwd":"/tmp/proj","tool_name":"Edit","tool_input":{"file_path":"/tmp/proj/a.ts","old_string":"x","new_string":"y\nz"}}"#)
        expect("permission request arrives", waitForPrompt(bridge, count: 1))
        if let prompt = bridge.prompts.first {
            expect("diff counts", prompt.added == 2 && prompt.removed == 1, "+\(prompt.added) -\(prompt.removed)")
            bridge.answer(prompt.id, reply: prompt.permissionReply(allow: true))
        }
        let editOut = text(edit.1)
        expect("allow reaches the hook", editOut.contains(#""behavior":"allow""#) && editOut.contains("PermissionRequest"), editOut)
        expect("answered prompt is gone", bridge.prompts.isEmpty)

        // Deny was the one reply nothing exercised, here or by hand: the island's own refusal. It has to
        // carry a message, or the turn reports a refusal with no reason, and it must NOT interrupt, or a
        // single "no" to one command kills the whole turn.
        let denied = client(#"{"hook_event_name":"PermissionRequest","session_id":"s1","cwd":"/tmp/proj","tool_name":"Bash","tool_input":{"command":"rm -rf build"}}"#)
        expect("a command request arrives", waitForPrompt(bridge, count: 1))
        if let prompt = bridge.prompts.first { bridge.answer(prompt.id, reply: prompt.permissionReply(allow: false)) }
        let deniedOut = text(denied.1)
        expect("deny reaches the hook", deniedOut.contains(#""behavior":"deny""#), deniedOut)
        expect("a denial says who refused it", deniedOut.contains("Denied from Session Deck"), deniedOut)
        expect("a denial does not interrupt the turn", deniedOut.contains(#""interrupt":false"#), deniedOut)

        let ask = client(#"{"hook_event_name":"PreToolUse","session_id":"s2","cwd":"/tmp/proj","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which target?","header":"T","multiSelect":false,"options":[{"label":"Production","description":"p"},{"label":"Staging","description":"s"}]}]}}"#)
        expect("question arrives", waitForPrompt(bridge, count: 1))
        if let prompt = bridge.prompts.first {
            bridge.answer(prompt.id, reply: prompt.answerReply(["Which target?": "Staging"]))
        }
        let askOut = text(ask.1)
        expect("answer reaches the hook", askOut.contains(#""Which target?":"Staging""#) && askOut.contains(#""permissionDecision":"allow""#) && askOut.contains("updatedInput"), askOut)

        let gone = client(#"{"hook_event_name":"PermissionRequest","session_id":"s3","cwd":"/tmp","tool_name":"Bash","tool_input":{"command":"rm x"}}"#)
        expect("third request arrives", waitForPrompt(bridge, count: 1))
        gone.0.terminate()
        expect("prompt is dropped when the hook goes away", waitForPrompt(bridge, count: 0))

        let terminal = client(#"{"hook_event_name":"PermissionRequest","session_id":"s4","cwd":"/tmp","tool_name":"Bash","tool_input":{"command":"ls"}}"#)
        expect("fourth request arrives", waitForPrompt(bridge, count: 1))
        if let prompt = bridge.prompts.first { bridge.answer(prompt.id, reply: nil) }
        expect("Ask in terminal prints nothing", text(terminal.1).isEmpty)

        // A card the user answers somewhere else: Claude Code leaves the hook running, so the transcript
        // is the only thing that says so. Measured 2026-12-17 on a hook that held a card for 1 m 45 s.
        func line(_ type: String, _ block: String) -> String {
            #"{"type":"\#(type)","message":{"content":[\#(block)]}}"#
        }
        let use = #"{"type":"tool_use","name":"Bash","id":"toolu_A"}"#
        let olderUse = #"{"type":"tool_use","name":"Bash","id":"toolu_OLD"}"#
        let result = #"{"type":"tool_result","tool_use_id":"toolu_A"}"#
        let otherResult = #"{"type":"tool_result","tool_use_id":"toolu_ZZ"}"#

        let open = PromptResolution.lastCall(transcript: line("assistant", use), tool: "Bash")
        expect("a call with no result reads as open", open?.id == "toolu_A" && open?.resolved == false,
               String(describing: open))
        let answered = PromptResolution.lastCall(transcript: [line("assistant", use), line("user", result)].joined(separator: "\n"), tool: "Bash")
        expect("a call whose result is in reads as answered", answered?.id == "toolu_A" && answered?.resolved == true,
               String(describing: answered))
        let elsewhere = PromptResolution.lastCall(transcript: [line("assistant", use), line("user", otherResult)].joined(separator: "\n"), tool: "Bash")
        expect("another call's result does not answer this one", elsewhere?.resolved == false, String(describing: elsewhere))
        expect("a call of another tool is not this card's", PromptResolution.lastCall(transcript: line("assistant", use), tool: "Edit") == nil)
        let blob = PromptResolution.lastCall(transcript: [line("assistant", use), line("api-request-blob", olderUse)].joined(separator: "\n"), tool: "Bash")
        expect("a request snapshot does not stand in for the conversation", blob?.id == "toolu_A", String(describing: blob))

        expect("nothing to go on: wait", PromptResolution.step(watched: nil, call: nil) == .wait)
        expect("first look at an open call latches on to it", PromptResolution.step(watched: nil, call: ("toolu_A", false)) == .watch("toolu_A"))
        expect("first look at a finished call never drops the card",
               PromptResolution.step(watched: nil, call: ("toolu_A", true)) == .wait)
        expect("the latched call being answered drops the card",
               PromptResolution.step(watched: "toolu_A", call: ("toolu_A", true)) == .drop)
        expect("the latched call still open keeps the card",
               PromptResolution.step(watched: "toolu_A", call: ("toolu_A", false)) == .wait)
        expect("a newer call of the same tool is not the one we latched on to",
               PromptResolution.step(watched: "toolu_A", call: ("toolu_B", true)) == .wait)

        // Which session is asking: the payload names it only by Claude Code's id.
        func fixture(_ id: String, _ title: String, cliSessionId: String? = nil, terminalId: String? = nil) -> Session {
            var session = Session(id: id, instanceId: "i", title: title, project: "p", cwd: "/tmp/p", branch: nil,
                                  lastActivity: Date(), detail: nil, state: .running, liveStatus: nil,
                                  isStarred: false, parentId: nil, pullRequests: [], group: nil)
            session.cliSessionId = cliSessionId
            if let terminalId {
                session.cli = CLIInfo(sessionId: terminalId, cwd: "/tmp/p", pid: nil, hostBundleId: nil, hostName: nil)
            }
            return session
        }
        let desk = fixture("local_1", "AI Operator", cliSessionId: "code-7")
        let term = fixture("local_2", "Session-deck repository", terminalId: "code-9")
        func asking(_ sessionId: String) -> String? {
            let prompt = PendingPrompt(id: "p", sessionId: sessionId, cwd: "/tmp/p", kind: .questions([]),
                                       tool: "Bash", transcriptPath: nil, event: "PermissionRequest",
                                       toolInput: Data(), receivedAt: Date())
            return Store.session(for: prompt, in: [desk, term])?.title
        }
        var watched = desk
        watched.isOpenInClaude = true
        expect("a request for the window you are looking at goes back to it",
               Store.handsBack(session: watched, instancePid: 42, frontPid: 42))
        expect("another app in front keeps the card in the island",
               !Store.handsBack(session: watched, instancePid: 42, frontPid: 7))
        expect("a session not open in Claude keeps the card in the island",
               !Store.handsBack(session: desk, instancePid: 42, frontPid: 42))

        expect("a desktop session is found by its cliSessionId", asking("code-7") == "AI Operator", asking("code-7") ?? "nil")
        expect("a terminal session is found by its CLI id", asking("code-9") == "Session-deck repository", asking("code-9") ?? "nil")
        expect("an unknown session names nobody", asking("code-nope") == nil, asking("code-nope") ?? "nil")

        unlink(socket)
        print(failures == 0 ? "all passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
