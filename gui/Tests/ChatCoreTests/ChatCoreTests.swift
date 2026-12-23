import XCTest
@testable import ChatCore

final class ChatCoreTests: XCTestCase {

    // MARK: - line buffer

    func testLineBufferSplitsAcrossChunks() {
        var b = LineBuffer()
        XCTAssertEqual(b.append(Data("{\"a\":".utf8)), [])
        XCTAssertEqual(b.append(Data("1}\n{\"b\":2}\n{\"c\"".utf8)), ["{\"a\":1}", "{\"b\":2}"])
        XCTAssertEqual(b.append(Data(":3}\r\n".utf8)), ["{\"c\":3}"])
        XCTAssertNil(b.flush())
    }

    func testLineBufferKeepsSplitCharacterWhole() {
        // "é" is two bytes; the chunk boundary falls between them
        let bytes = Array("café\n".utf8)
        var b = LineBuffer()
        XCTAssertEqual(b.append(Data(bytes[0..<4])), [])
        XCTAssertEqual(b.append(Data(bytes[4...])), ["café"])
    }

    func testLineBufferFlushesUnterminatedTail() {
        var b = LineBuffer()
        _ = b.append(Data("tail".utf8))
        XCTAssertEqual(b.flush(), "tail")
    }

    // MARK: - parsing

    func testMalformedLinesThrowInsteadOfCrashing() {
        for bad in ["", "not json", "[1,2]", "{\"no\":\"type\"}", "{\"type\":"] {
            XCTAssertThrowsError(try StreamEvent.parse(bad), bad)
        }
    }

    func testUnknownTypesAreOther() throws {
        XCTAssertEqual(try StreamEvent.parse(#"{"type":"rate_limit_event","x":1}"#),
                       .other(type: "rate_limit_event", subtype: nil))
        XCTAssertEqual(try StreamEvent.parse(#"{"type":"system","subtype":"hook_started"}"#),
                       .other(type: "system", subtype: "hook_started"))
        XCTAssertEqual(try StreamEvent.parse(#"{"type":"brand_new_thing"}"#),
                       .other(type: "brand_new_thing", subtype: nil))
    }

    func testToolUseAndResult() throws {
        var t = Transcript()
        t.addUser("run the tests")
        _ = t.apply(try StreamEvent.parse(#"""
        {"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"tu1","name":"Bash","input":{"command":"npm test","description":"Run tests"}}]}}
        """#))
        guard case .tool(let card) = t.items[1] else { return XCTFail("no tool card") }
        XCTAssertEqual(card.name, "Bash")
        XCTAssertEqual(card.summary, "npm test")
        XCTAssertEqual(card.status, .running)

        _ = t.apply(try StreamEvent.parse(#"""
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu1","content":[{"type":"text","text":"3 passed"}]}]}}
        """#))
        guard case .tool(let done) = t.items[1] else { return XCTFail() }
        XCTAssertEqual(done.result, "3 passed")
        XCTAssertEqual(done.status, .done)
    }

    func testDeniedToolIsMarked() throws {
        var t = Transcript()
        t.addUser("delete it")
        _ = t.apply(try StreamEvent.parse(#"""
        {"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"tu9","name":"Bash","input":{"command":"rm -rf x"}}]}}
        """#))
        _ = t.apply(try StreamEvent.parse(#"""
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu9","is_error":true,"content":"Claude requested permissions to use Bash, but you haven't granted it yet."}]}}
        """#))
        _ = t.apply(try StreamEvent.parse(#"""
        {"type":"result","subtype":"success","is_error":false,"result":"I couldn't.","session_id":"s","permission_denials":[{"tool_name":"Bash","tool_use_id":"tu9","tool_input":{}}]}
        """#))
        guard case .tool(let card) = t.items[1] else { return XCTFail() }
        XCTAssertEqual(card.status, .denied)
        XCTAssertEqual(t.lastDeniedTools, ["Bash"])
        XCTAssertFalse(t.turnActive)
    }

    func testSubagentIsFollowedOnItsCard() throws {
        var t = Transcript()
        t.addUser("look it up")
        func feed(_ line: String) throws { _ = t.apply(try StreamEvent.parse(line)) }
        try feed(#"{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"ag1","name":"Agent","input":{"subagent_type":"Explore","description":"Find the config","prompt":"Where is it?","run_in_background":false}}]}}"#)
        try feed(#"{"type":"assistant","parent_tool_use_id":"ag1","message":{"id":"m2","content":[{"type":"tool_use","id":"in1","name":"Read","input":{"file_path":"/srv/app/settings.py"}}]}}"#)
        try feed(#"{"type":"system","subtype":"task_progress","tool_use_id":"ag1","usage":{"total_tokens":3565,"tool_uses":1,"duration_ms":2088},"last_tool_name":"Read"}"#)
        try feed(#"{"type":"user","parent_tool_use_id":"ag1","message":{"content":[{"type":"tool_result","tool_use_id":"in1","content":"ok"}]}}"#)
        try feed(#"{"type":"assistant","parent_tool_use_id":"ag1","message":{"id":"m3","content":[{"type":"text","text":"It is in settings.py."}]}}"#)

        // nothing of the subagent's own becomes a row
        XCTAssertEqual(t.items.count, 2)
        guard case .tool(let running) = t.items[1], let run = running.agent else { return XCTFail() }
        XCTAssertTrue(running.isBusy)
        XCTAssertEqual(run.title, "Find the config")
        XCTAssertEqual(run.steps.map(\.name), ["Read"])
        XCTAssertEqual(run.steps[0].status, .done)
        XCTAssertEqual(run.toolUses, 1)
        XCTAssertEqual(run.durationMS, 2088)
        XCTAssertEqual(run.lastText, "It is in settings.py.")

        try feed(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"ag1","content":"settings.py"}]}}"#)
        guard case .tool(let done) = t.items[1] else { return XCTFail() }
        XCTAssertFalse(done.isBusy)
        XCTAssertEqual(done.agent?.finished, true)
        XCTAssertEqual(done.result, "settings.py")
    }

    func testSlashCommandsLeaveSomethingOnScreen() throws {
        var t = Transcript()
        func feed(_ line: String) throws { _ = t.apply(try StreamEvent.parse(line)) }
        func notices() -> [String] {
            t.items.compactMap { if case .notice(_, let s, _) = $0 { return s } else { return nil } }
        }
        t.addUser("an earlier message")
        t.addUser("/clear")
        try feed(#"{"type":"conversation_reset","new_conversation_id":"c2","trigger":"clear"}"#)
        // the screen starts over: only the notice is left
        XCTAssertEqual(t.items.count, 1)
        try feed(#"{"type":"system","subtype":"init","session_id":"s2","model":"m","tools":[]}"#)
        try feed(#"{"type":"result","subtype":"success","is_error":false,"result":"","session_id":"s2"}"#)
        XCTAssertEqual(t.sessionID, "s2")
        XCTAssertEqual(notices().count, 1)
        XCTAssertTrue(notices()[0].hasPrefix("Conversation cleared"))

        t.addUser("/compact")
        try feed(#"{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"manual","pre_tokens":45210,"post_tokens":17100}}"#)
        try feed(#"{"type":"user","message":{"role":"user","content":"<local-command-stdout>Compacted </local-command-stdout>"}}"#)
        try feed(#"{"type":"result","subtype":"success","is_error":false,"result":"","session_id":"s2"}"#)
        XCTAssertEqual(notices().last, "Conversation compacted: 45k → 17k tokens.")

        // a command whose only answer is the result line
        t.addUser("/cost")
        let before = t.items.count
        try feed(#"{"type":"result","subtype":"success","is_error":false,"result":"<local-command-stdout>Total cost: $0.12</local-command-stdout>","session_id":"s2"}"#)
        XCTAssertEqual(t.items.count, before + 1)
        guard case .assistant(_, let text, _) = t.items[before] else { return XCTFail() }
        XCTAssertEqual(text, "Total cost: $0.12")

        // an ordinary answer is not shown twice
        t.addUser("hi")
        try feed(#"{"type":"assistant","message":{"id":"m9","content":[{"type":"text","text":"Hello."}]}}"#)
        let count = t.items.count
        try feed(#"{"type":"result","subtype":"success","is_error":false,"result":"Hello.","session_id":"s2"}"#)
        XCTAssertEqual(t.items.count, count)

        t.addUser("/rc")
        try feed(#"{"type":"assistant","message":{"id":"m10","model":"<synthetic>","content":[{"type":"text","text":"/rc isn't available in this environment."}]}}"#)
        XCTAssertTrue(notices().last?.contains("Open Terminal") == true)
    }

    func testBackgroundAgentStaysBusyUntilItReports() throws {
        var t = Transcript()
        t.addUser("check both")
        func feed(_ line: String) throws { _ = t.apply(try StreamEvent.parse(line)) }
        try feed(#"{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"bg1","name":"Agent","input":{"subagent_type":"general-purpose","description":"Audit logs","prompt":"p","run_in_background":true}}]}}"#)
        // the tool call returns at once; the agent has only been launched
        try feed(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"bg1","content":"Launched."}]}}"#)
        try feed(#"{"type":"system","subtype":"task_started","task_id":"t1","tool_use_id":"bg1","description":"Audit logs","subagent_type":"general-purpose","is_backgrounded":true,"task_type":"local_agent"}"#)
        // an ordinary command is a task too, but not one worth listing
        try feed(#"{"type":"system","subtype":"task_started","task_id":"b1","tool_use_id":"x","description":"ls","is_backgrounded":false,"task_type":"local_bash"}"#)
        try feed(#"{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"t1","task_type":"local_agent","subagent_type":"general-purpose","description":"Audit logs"}]}"#)
        try feed(#"{"type":"system","subtype":"task_progress","task_id":"t1","tool_use_id":"bg1","usage":{"total_tokens":500,"tool_uses":2,"duration_ms":9000},"last_tool_name":"Grep"}"#)
        try feed(#"{"type":"result","subtype":"success","is_error":false,"result":"Started.","session_id":"s"}"#)
        guard case .tool(let launched) = t.items[1] else { return XCTFail() }
        XCTAssertEqual(launched.status, .done)
        XCTAssertTrue(launched.isBusy, "a launched background agent is still working")
        XCTAssertEqual(t.tasks.map(\.title), ["Audit logs"])
        XCTAssertEqual(t.tasks[0].status, .running)
        XCTAssertEqual(t.tasks[0].lastTool, "Grep")

        try feed(#"{"type":"system","subtype":"task_notification","task_id":"t1","tool_use_id":"bg1","status":"completed","summary":"Nothing unusual.","usage":{"total_tokens":900,"tool_uses":4,"duration_ms":61000}}"#)
        try feed(#"{"type":"system","subtype":"background_tasks_changed","tasks":[]}"#)
        guard case .tool(let done) = t.items[1] else { return XCTFail() }
        XCTAssertFalse(done.isBusy)
        XCTAssertEqual(done.agent?.report, "Nothing unusual.")
        XCTAssertEqual(done.agent?.toolUses, 4)
        XCTAssertEqual(t.tasks.map(\.status), [.completed])
        XCTAssertEqual(t.tasks[0].toolUses, 4)
        // the next request starts a clean list
        t.addUser("thanks")
        XCTAssertTrue(t.tasks.isEmpty)
    }

    func testSubagentEventsStayOutOfTheList() throws {
        var t = Transcript()
        let changes = t.apply(try StreamEvent.parse(#"""
        {"type":"assistant","parent_tool_use_id":"tu1","message":{"id":"m2","content":[{"type":"text","text":"inner"}]}}
        """#))
        XCTAssertTrue(changes.isEmpty)
        XCTAssertTrue(t.items.isEmpty)
    }

    func testErrorResultShowsANotice() throws {
        var t = Transcript()
        t.addUser("go")
        _ = t.apply(try StreamEvent.parse(
            #"{"type":"result","subtype":"error_max_turns","is_error":true,"session_id":"s"}"#))
        guard case .notice(_, let text, true) = t.items.last else { return XCTFail() }
        XCTAssertTrue(text.contains("turn limit"))
    }

    // MARK: - a real capture

    private func fixtureLines() throws -> [String] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "two-turns",
                                                  withExtension: "jsonl",
                                                  subdirectory: "Fixtures"))
        return try String(contentsOf: url).split(separator: "\n").map(String.init)
    }

    /// Two turns on one process, captured from Claude Code 2.1.334.
    func testRealCaptureBuildsTwoBubbles() throws {
        let lines = try fixtureLines()
        var t = Transcript()
        var sawStreaming = false
        t.addUser("count")
        for (n, line) in lines.enumerated() {
            let event = try StreamEvent.parse(line)
            _ = t.apply(event)
            if case .assistant(_, let text, true)? = t.items.last, !text.isEmpty {
                sawStreaming = true
            }
            // the second message goes out after the first result
            if case .result = event, n < lines.count - 1 { t.addUser("say ok") }
        }
        XCTAssertTrue(sawStreaming, "text should arrive as deltas before the full block")
        XCTAssertEqual(t.sessionID, "e09b1d79-4014-47af-93a7-5a6556092a81")
        XCTAssertFalse(t.turnActive)

        let texts: [String] = t.items.compactMap {
            if case .assistant(_, let text, let streaming) = $0 {
                XCTAssertFalse(streaming)
                return text
            }
            return nil
        }
        XCTAssertEqual(texts.count, 2, "one bubble per turn, not one per event")
        XCTAssertTrue(texts[0].hasPrefix("1\n2\n3\n"))
        XCTAssertTrue(texts[0].hasSuffix("400"))
        XCTAssertEqual(texts[1], "ok")
    }

    /// Feeding the capture in arbitrary chunks gives the same lines.
    func testRealCaptureSurvivesAnyChunking() throws {
        let lines = try fixtureLines()
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        var b = LineBuffer()
        var got: [String] = []
        var i = 0, size = 1
        while i < data.count {
            let end = min(data.count, i + size)
            got += b.append(data.subdata(in: i..<end))
            i = end
            size = size % 977 + 13
        }
        XCTAssertEqual(got, lines)
    }

    // MARK: - commands

    func testCommandQuotesTheFolder() {
        let s = ClaudeCommand.script(ClaudeLaunch(projectDir: "/srv/it's here/app"))
        XCTAssertTrue(s.contains(#"cd -- '/srv/it'\''s here/app'"#))
        let home = ClaudeCommand.script(ClaudeLaunch(projectDir: "~/my app"))
        XCTAssertTrue(home.contains(#"cd -- "$HOME"/'my app'"#))
    }

    func testCommandFlags() {
        let fresh = ClaudeCommand.claudeArgs(ClaudeLaunch(projectDir: "/x"))
        XCTAssertTrue(fresh.hasPrefix("claude -p --input-format stream-json "
            + "--output-format stream-json --verbose --include-partial-messages "
            + "--permission-prompt-tool stdio --permission-mode acceptEdits --allowedTools "))
        XCTAssertFalse(fresh.contains("--resume"))

        let resumed = ClaudeCommand.claudeArgs(
            ClaudeLaunch(projectDir: "/x", resume: "abc-123", preset: .readOnly))
        XCTAssertTrue(resumed.contains("--resume 'abc-123'"))
        XCTAssertTrue(resumed.hasSuffix("--allowedTools 'Read' 'Grep' 'Glob'"))
        XCTAssertFalse(resumed.contains("--permission-mode"))

        let full = ClaudeCommand.claudeArgs(ClaudeLaunch(projectDir: "/x", preset: .fullTrust))
        XCTAssertTrue(full.hasSuffix("--permission-mode bypassPermissions"))
    }

    func testUserLineIsOneLineAndRoundTrips() {
        let text = "first line\nsecond \"quoted\" line\twith tab"
        let line = ClaudeCommand.userLine(text)
        XCTAssertFalse(line.contains("\n"))
        XCTAssertEqual(ClaudeCommand.text(ofUserLine: line), text)
    }

    func testLoginWrapSurvivesAShell() throws {
        // the wrapped command must come out of two shells intact
        let script = "printf '%s' \"it's $HOME-ish\""
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", ClaudeCommand.loginWrap(script)]
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(out, "it's \(NSHomeDirectory())-ish")
    }

    // MARK: - store and log

    func testStoreAndLogReplay() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatcore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ChatStore(directory: dir)
        var record = ChatRecord(server: "box", projectDir: "/srv/app")
        record.title = chatTitle(from: "  add a login page\nplease")
        store.save(record)
        store.update(id: record.id) { $0.sessionID = "sess-1" }
        store.updateWorkspace(server: "box", projectDir: "/srv/app") {
            $0.preset = .readOnly
            $0.shellHistory.append("git status")
        }

        let reopened = ChatStore(directory: dir)
        XCTAssertEqual(reopened.chats.first?.title, "add a login page")
        XCTAssertEqual(reopened.chat(server: "box", sessionID: "sess-1")?.id, record.id)
        XCTAssertEqual(reopened.workspace(server: "box", projectDir: "/srv/app").preset, .readOnly)

        let log = ChatLog(url: store.logURL(chatID: record.id))
        log.append(.sent, ClaudeCommand.userLine("count"))
        for line in try fixtureLines() { log.append(.received, line) }
        log.append(.received, "this line is garbage")
        log.append(.shell, ShellCardCodec.encode(ShellCard(
            id: "sh-1", command: "git status", output: "clean\n", exitCode: 0,
            startedAt: Date(), duration: 0.2, stopped: false)))

        let t = ChatLog(url: store.logURL(chatID: record.id)).replay()
        XCTAssertEqual(t.sessionID, "e09b1d79-4014-47af-93a7-5a6556092a81")
        guard case .user(_, "count") = t.items.first else { return XCTFail() }
        guard case .shell(let card) = t.items.last else { return XCTFail() }
        XCTAssertEqual(card.exitCode, 0)
        XCTAssertEqual(t.items.filter { if case .assistant = $0 { return true }; return false }.count, 2)
    }

    // MARK: - engine

    /// A transport that plays back canned lines, to test the engine's rules.
    private final class FakeTransport: ChatTransport {
        var onLine: ((String) -> Void)?
        var onStderr: ((String) -> Void)?
        var onClosed: ((Int32) -> Void)?
        var isOpen = false
        var opens: [String?] = []
        var sent: [String] = []
        func open(resume: String?) { isOpen = true; opens.append(resume) }
        func send(_ line: String) { sent.append(line) }
        func close(endRemote: Bool) { isOpen = false }
    }

    func testEngineReusesTheProcessAndResumesAfterADrop() {
        let fake = FakeTransport()
        let engine = ChatEngine(transport: fake)
        var states: [ChatEngine.State] = []
        var saved: [String] = []
        engine.onState = { states.append($0) }
        engine.onSessionID = { saved.append($0) }

        engine.send("one")
        XCTAssertEqual(fake.opens.count, 1)
        XCTAssertNil(fake.opens[0])
        fake.onLine?(#"{"type":"system","subtype":"init","session_id":"S1"}"#)
        fake.onLine?("garbage that is not json")
        fake.onLine?(#"{"type":"result","subtype":"success","is_error":false,"session_id":"S1"}"#)
        XCTAssertEqual(engine.state, .ready)
        XCTAssertEqual(saved, ["S1"])

        engine.send("two")
        XCTAssertEqual(fake.opens.count, 1, "the second message must not restart Claude")
        XCTAssertEqual(fake.sent.count, 2)

        // the link drops mid-turn
        fake.isOpen = false
        fake.onStderr?("Connection to box closed by remote host.")
        fake.onClosed?(255)
        guard case .disconnected(let why) = engine.state else { return XCTFail() }
        XCTAssertTrue(why.contains("Disconnected"))

        engine.reconnect()
        XCTAssertEqual(fake.opens.last ?? nil, "S1", "reconnect must resume the session")
        XCTAssertEqual(engine.state, .ready)
    }

    func testEngineStopFallsBackToClosingTheChannel() {
        let fake = FakeTransport()
        let engine = ChatEngine(transport: fake, resume: "S7")
        engine.interruptGrace = 0.05
        engine.send("long task")
        XCTAssertEqual(fake.opens.first ?? nil, "S7")
        engine.stop()
        XCTAssertTrue(fake.sent.last?.contains("\"subtype\":\"interrupt\"") ?? false)

        let done = expectation(description: "fallback")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertFalse(fake.isOpen)

        engine.send("next")
        XCTAssertEqual(fake.opens.last ?? nil, "S7")
    }

    /// A message sent while the "is it still running?" probe is under way must
    /// start Claude Code; it used to wait forever behind the probe.
    func testSendDuringAttachProbeStillStarts() {
        var commands: [String] = []
        var pending: [(Result<String, Error>) -> Void] = []
        let transport = DurableTransport(
            chatID: "ABC", linesRead: 0,
            launch: { ClaudeLaunch(projectDir: "/tmp") },
            makeChannel: { ProcessChannel(executable: "/bin/sh", arguments: ["-c", $0]) },
            utility: { command, _, done in commands.append(command); pending.append(done) })
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("probe-\(UUID().uuidString).log")
        let engine = ChatEngine(transport: transport, log: ChatLog(url: url), resume: nil,
                                transcript: Transcript())
        engine.resumeIfRunning()
        engine.send("hello")
        XCTAssertEqual(commands.count, 2)
        XCTAssertFalse(commands[0].contains("new-session"))
        XCTAssertTrue(commands[1].contains("new-session"))
        // the probe answering late changes nothing
        pending[0](.success("lines=0\nstate=none\n"))
        XCTAssertEqual(engine.state, .working)
        XCTAssertEqual(commands.count, 2)
        transport.close(endRemote: false)
    }

    /// A restart ends the old Claude Code first. Starting again before that
    /// kill is done used to attach to the old one, with its old flags.
    func testOpenAfterRestartWaitsForTheKill() {
        var commands: [String] = []
        var pending: [(Result<String, Error>) -> Void] = []
        let transport = DurableTransport(
            chatID: "ABC", linesRead: 0,
            launch: { ClaudeLaunch(projectDir: "/tmp") },
            makeChannel: { ProcessChannel(executable: "/bin/sh", arguments: ["-c", $0]) },
            utility: { command, _, done in commands.append(command); pending.append(done) })
        transport.close(endRemote: true)
        XCTAssertTrue(commands[0].contains("kill-session"))
        transport.open(resume: "S1")
        transport.send("hello")
        XCTAssertEqual(commands.count, 1, "nothing starts until the kill is done")
        pending[0](.success(""))
        XCTAssertEqual(commands.count, 2)
        XCTAssertTrue(commands[1].contains("new-session"))
        transport.close(endRemote: false)
    }

    /// "Send now" hands the message to the running Claude Code. Nothing is
    /// interrupted or restarted, so its agents keep working.
    func testSteeringSendsWithoutStoppingTheTurn() {
        let fake = FakeTransport()
        let engine = ChatEngine(transport: fake)
        XCTAssertFalse(engine.steer("too early"), "no turn to receive it")
        engine.send("one")
        XCTAssertTrue(engine.steer("and also this"))
        XCTAssertEqual(engine.state, .working)
        XCTAssertTrue(fake.isOpen)
        XCTAssertEqual(fake.sent.count, 2)
        XCTAssertTrue(fake.sent[1].contains("and also this"))
        XCTAssertFalse(fake.sent.contains { $0.contains("interrupt") })
    }

    /// An interrupt Claude Code has acknowledged is not followed by ending
    /// Claude Code after the short grace period.
    func testAcknowledgedInterruptIsNotCutShort() {
        let fake = FakeTransport()
        let engine = ChatEngine(transport: fake)
        engine.interruptGrace = 0.05
        engine.acknowledgedGrace = 30
        engine.send("one")
        engine.stop()
        fake.onLine?(#"{"type":"control_response","response":{"subtype":"success","request_id":"stop-1","response":{}}}"#)
        let done = expectation(description: "grace over")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertTrue(fake.isOpen)
        XCTAssertEqual(engine.state, .working)
    }

    func testLiveModeAndModelLines() throws {
        let mode = ClaudeCommand.setModeLine(requestID: "m1", preset: .readOnly)
        XCTAssertTrue(mode.contains(#""subtype":"set_permission_mode""#))
        XCTAssertTrue(mode.contains(#""mode":"default""#))
        XCTAssertTrue(ClaudeCommand.setModelLine(requestID: "m2", model: "fable")
            .contains(#""model":"fable""#))
        XCTAssertFalse(ClaudeCommand.setModelLine(requestID: "m3", model: nil).contains("model\":"))
        XCTAssertEqual(PermissionPreset.fullTrust.claudeMode, "bypassPermissions")
    }

    /// Claude Code 2.1's answer to `initialize`, trimmed.
    func testModelListFromClaudeCode() {
        let out = """
        {"type":"system","subtype":"hook_started"}
        {"type":"control_response","response":{"subtype":"success","request_id":"models","response":{"models":[{"value":"default","displayName":"Default (recommended)","description":"Opus 5.5"},{"value":"fable","displayName":"Fable 5.2","description":"For your toughest challenges"},{"value":"claude-haiku-4-5","displayName":"Haiku 4.5","overflow":true}]}}}
        """
        let list = ChatModel.parseList(out)
        XCTAssertEqual(list.map { $0.id }, [nil, "fable"])
        XCTAssertEqual(list.map { $0.label }, ["Default model", "Fable 5.2"])
        XCTAssertEqual(ChatModel.label("fable", in: list), "Fable 5.2")
        XCTAssertTrue(ChatModel.parseList("not json").isEmpty)
    }

    func testSlashCommandListFromClaudeCode() {
        let out = """
        {"type":"control_response","response":{"subtype":"success","request_id":"models","response":{"commands":[{"name":"compact","description":"Free up context","argumentHint":"<instructions>","builtin":true},{"name":"seo-audit","description":"Full audit"},{"name":"__internal","description":"hidden"}],"models":[]}}}
        """
        let list = ChatModel.parseCommands(out)
        XCTAssertEqual(list.map(\.name), ["compact", "seo-audit"])
        XCTAssertEqual(list[0].argument, "<instructions>")
        XCTAssertTrue(list[0].builtin)
        XCTAssertFalse(list[1].builtin)
    }

    func testTranscriptAsMarkdown() {
        var t = Transcript()
        t.addUser("hello")
        t.addReply("**Status**")
        XCTAssertEqual(t.markdown, "**You:** hello\n\n**Status**\n")
    }

    // MARK: - permission requests and questions

    private let askBash = #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"touch a"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"touch a"}],"behavior":"allow","destination":"localSettings"}],"tool_use_id":"t1"}}"#

    func testPermissionRequestBecomesAPendingPrompt() throws {
        var t = Transcript()
        _ = t.apply(try StreamEvent.parse(askBash))
        let card = try XCTUnwrap(t.pendingPrompt)
        XCTAssertEqual(card.toolName, "Bash")
        XCTAssertEqual(card.summary, "touch a")
        XCTAssertNotNil(card.rule)
        XCTAssertFalse(card.isQuestion)
        // a turn that ends leaves nothing waiting
        _ = t.endTurn()
        XCTAssertNil(t.pendingPrompt)
    }

    func testAllowAlwaysKeepsTheRuleForTheSessionOnly() throws {
        guard case .promptRequest(let r) = try StreamEvent.parse(askBash) else { return XCTFail() }
        let line = ClaudeCommand.promptResponse(requestID: "r1", allow: true, input: r.input,
                                                rule: r.rule)
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let outer = try XCTUnwrap(o["response"] as? [String: Any])
        XCTAssertEqual(outer["request_id"] as? String, "r1")
        let inner = try XCTUnwrap(outer["response"] as? [String: Any])
        XCTAssertEqual(inner["behavior"] as? String, "allow")
        XCTAssertEqual((inner["updatedInput"] as? [String: Any])?["command"] as? String, "touch a")
        let rules = try XCTUnwrap(inner["updatedPermissions"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["destination"] as? String, "session")
        XCTAssertEqual(ClaudeCommand.promptAnswer(ofLine: line)?.status, .allowed)

        let deny = ClaudeCommand.promptResponse(requestID: "r1", allow: false, input: r.input)
        XCTAssertEqual(ClaudeCommand.promptAnswer(ofLine: deny)?.status, .denied)
    }

    func testQuestionsAreParsedAndAnswered() throws {
        let ask = #"{"type":"control_request","request_id":"q1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Which colour?","header":"Colour","options":[{"label":"Red","description":"r"},{"label":"Blue","description":"b"}],"multiSelect":false}]},"tool_use_id":"t2"}}"#
        var t = Transcript()
        _ = t.apply(try StreamEvent.parse(ask))
        let card = try XCTUnwrap(t.pendingPrompt)
        XCTAssertTrue(card.isQuestion)
        XCTAssertEqual(card.questions.first?.options.map(\.label), ["Red", "Blue"])
        let line = ClaudeCommand.promptResponse(requestID: "q1", allow: true, input: card.input,
                                                answers: [("Which colour?", "Blue")])
        let answer = try XCTUnwrap(ClaudeCommand.promptAnswer(ofLine: line))
        XCTAssertEqual(answer.status, .answered)
        XCTAssertEqual(answer.answer, "Blue")
        XCTAssertNotNil(t.resolvePrompt(id: "q1", status: answer.status, answer: answer.answer))
        XCTAssertNil(t.pendingPrompt)
    }

    func testUnknownRequestsStillGetAReply() throws {
        let line = #"{"type":"control_request","request_id":"x9","request":{"subtype":"elicitation"}}"#
        guard case .unsupportedRequest(let id, let subtype) = try StreamEvent.parse(line)
        else { return XCTFail() }
        XCTAssertEqual(id, "x9")
        XCTAssertEqual(subtype, "elicitation")
        XCTAssertTrue(ClaudeCommand.unsupportedResponse(requestID: id).contains(#""subtype":"error""#))
    }

    func testPlanAndAskPresets() {
        XCTAssertTrue(ClaudeCommand.claudeArgs(ClaudeLaunch(projectDir: "/x", preset: .plan))
            .contains("--permission-mode plan"))
        let ask = ClaudeCommand.claudeArgs(ClaudeLaunch(projectDir: "/x", preset: .ask))
        XCTAssertFalse(ask.contains("--permission-mode"))
        XCTAssertFalse(ask.contains("--allowedTools"))
        XCTAssertTrue(ask.contains("--permission-prompt-tool stdio"))
    }
}

final class PowerShellTests: XCTestCase {
    func testPathsConvertBothWays() {
        XCTAssertEqual(PowerShell.nativePath("/C:/Users/me/app"), "C:\\Users\\me\\app")
        XCTAssertEqual(PowerShell.nativePath("/C:"), "C:\\")
        XCTAssertEqual(PowerShell.nativePath("~/code"), "~\\code")
        XCTAssertEqual(PowerShell.slashPath("C:\\Users\\me\\"), "/C:/Users/me")
        XCTAssertEqual(PowerShell.slashPath("C:\\"), "/C:")
        XCTAssertEqual(PowerShell.slashPath("/C:/Users"), "/C:/Users")
        XCTAssertEqual(PowerShell.lastComponent("C:\\Users\\me\\app"), "app")
        XCTAssertEqual(PowerShell.lastComponent("/srv/app"), "app")
    }

    func testPathExpressionsAreQuoted() {
        XCTAssertEqual(PowerShell.pathExpr("~"), "$HOME")
        XCTAssertEqual(PowerShell.pathExpr("~/it's"), "(Join-Path $HOME 'it''s')")
        XCTAssertEqual(PowerShell.pathExpr("/C:/a b"), "'C:\\a b'")
        XCTAssertEqual(PowerShell.quote("a\u{2019}b"), "'a\u{2019}\u{2019}b'")
    }

    func testWindowsLaunchIsOneShellNeutralCommand() {
        let l = ClaudeLaunch(projectDir: "C:\\app", preset: .acceptEdits, windows: true)
        let command = ClaudeCommand.launchCommand(l)
        XCTAssertTrue(command.hasPrefix("powershell -NoLogo "))
        // nothing any shell would interpret: only the base64 alphabet follows
        let payload = command.components(separatedBy: "-EncodedCommand ").last ?? ""
        XCTAssertFalse(payload.isEmpty)
        XCTAssertTrue(payload.allSatisfy { $0.isLetter || $0.isNumber || "+/=".contains($0) })
        XCTAssertTrue(ClaudeCommand.windowsScript(l).contains("'Bash(git status:*)'"))
        XCTAssertFalse(ClaudeCommand.launchCommand(ClaudeLaunch(projectDir: "/app")).contains("powershell"))
    }

    func testExitMarkerNamesTheRealFailure() {
        XCTAssertEqual(ChatEngine.explain(exit: 1, stderr: ["shh-exit:97"]),
                       "That folder doesn't exist on the server.")
    }
}

final class WindowsDurableTests: XCTestCase {
    private let launch = ClaudeLaunch(projectDir: "C:\\Users\\me\\it's here", windows: true)

    /// On Windows the durable transport sends PowerShell, never sh or tmux,
    /// and the long setup script travels on stdin, not the command line.
    func testWindowsChatIsStartedDetached() throws {
        var commands: [String] = [], inputs: [Data?] = []
        let transport = DurableTransport(
            chatID: "ABCDEF12", linesRead: 0, launch: { self.launch },
            makeChannel: { ProcessChannel(executable: "/bin/sh", arguments: ["-c", $0]) },
            utility: { command, input, _ in commands.append(command); inputs.append(input) })
        transport.open(resume: "S1")
        XCTAssertEqual(commands, [WindowsDurable.stdinCommand])
        XCTAssertLessThan(commands[0].count, 2000, "has to fit a cmd.exe command line")
        let payload = try XCTUnwrap(inputs[0])
        let script = String(decoding: try XCTUnwrap(Data(base64Encoded: payload)), as: UTF8.self)
        XCTAssertTrue(script.contains(".sshclaude\\abcdef12"))
        XCTAssertTrue(script.contains("Win32_Process -MethodName Create"))
        XCTAssertTrue(script.contains("'C:\\Users\\me\\it''s here'"))
        XCTAssertFalse(script.contains("new-session"))
        transport.close(endRemote: false)
    }

    func testAttachOnlyNeverStartsAnything() {
        let s = WindowsDurable.setupScript(chatID: "abc", launch: launch, attachOnly: true)
        XCTAssertTrue(s.hasSuffix("'state=none'"))
        XCTAssertFalse(s.contains("MethodName Create"))
    }

    func testRunnerCarriesTheLaunchCommand() {
        let r = WindowsDurable.runner(chatID: "abc", launch: launch)
        let inner = PowerShell.command(ClaudeCommand.windowsScript(launch))
        XCTAssertTrue(r.contains(String(inner.dropFirst("powershell ".count))))
        XCTAssertTrue(r.contains("shh_exit"))
    }

    func testChatIDCannotLeaveItsFolder() {
        XCTAssertEqual(WindowsDurable.safe("..\\..\\AB-12';x"), "ab-12")
    }
}
