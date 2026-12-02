import ChatCore
import Foundation

// Drives the chat engine from a terminal.
//
//   chatprobe --dir <folder> [--resume <id>] [--model <m>] [--preset <p>]
//             [--ssh "<ssh arguments ending in the host>"] [--log <file>] <step>...
//
// Each step is a message to send; the next one goes out when the turn ends.
// A step of the form `@stop=<seconds>` presses Stop that long into the turn
// that follows it. Without --ssh the remote command runs in a local shell,
// which exercises everything except ssh itself.

var dir = FileManager.default.currentDirectoryPath
var resume: String?, model: String?, sshArgs: [String]?, logPath: String?
var preset = PermissionPreset.acceptEdits
var steps: [String] = []
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    func value() -> String { args.isEmpty ? "" : args.removeFirst() }
    switch a {
    case "--dir": dir = value()
    case "--resume": resume = value()
    case "--model": model = value()
    case "--preset": preset = PermissionPreset(rawValue: value()) ?? .acceptEdits
    case "--ssh": sshArgs = value().split(separator: " ").map(String.init)
    case "--log": logPath = value()
    default: steps.append(a)
    }
}

let transport = DirectTransport(
    launch: { ClaudeLaunch(projectDir: dir, preset: preset, model: model) },
    makeChannel: { command in
        if let sshArgs {
            return ProcessChannel(executable: "/usr/bin/ssh", arguments: ["-T"] + sshArgs + [command])
        }
        return ProcessChannel(executable: "/bin/sh", arguments: ["-c", command])
    })
let log = logPath.map { ChatLog(url: URL(fileURLWithPath: $0)) }
let engine = ChatEngine(transport: transport, log: log, resume: resume)

func out(_ s: String) { FileHandle.standardOutput.write(Data(s.utf8)) }

var printed: [String: Int] = [:]
var pid: Int32?
engine.onChanges = { changes in
    for c in changes {
        let index: Int
        switch c { case .appended(let i), .updated(let i): index = i }
        switch engine.transcript.items[index] {
        case .prompt(let card):
            guard card.status == .pending else { break }
            print("[asks: \(card.toolName) \(card.summary)] -> allowed")
            engine.answerPrompt(id: card.id, allow: true, answers: card.isQuestion
                ? card.questions.map { ($0.question, $0.options.first?.label ?? "yes") } : nil)
        case .assistant(let id, let text, let streaming):
            let done = printed[id] ?? 0
            if text.count > done { out(String(text.dropFirst(done))); printed[id] = text.count }
            if !streaming { out("\n") }
        case .tool(let card):
            out("\n[tool \(card.name) \(card.summary) — \(card.status)]\n")
        case .notice(_, let text, let isError):
            out("\n[\(isError ? "error" : "note")] \(text)\n")
        case .user(_, let text):
            out("\n> \(text)\n")
        case .shell:
            break
        }
    }
}
engine.onSessionID = { out("[session \($0)]\n") }
engine.onRawLine = { direction, line, malformed in
    if malformed { out("[malformed line: \(line.prefix(80))]\n") }
    if direction == .received, line.contains("\"type\":\"control_response\"") {
        out("[control_response]\n")
    }
}
engine.onState = { state in
    out("[state \(state)]\n")
    if case .disconnected = state { exit(2) }
}

func next() {
    var stopAfter: Double?
    while let s = steps.first, s.hasPrefix("@stop=") {
        stopAfter = Double(s.dropFirst(6))
        steps.removeFirst()
    }
    guard !steps.isEmpty else {
        engine.shutdown()
        exit(0)
    }
    engine.send(steps.removeFirst())
    if let stopAfter {
        DispatchQueue.main.asyncAfter(deadline: .now() + stopAfter) {
            out("\n[pressing stop]\n")
            engine.stop()
        }
    }
}
engine.onTurnEnd = { _ in DispatchQueue.main.async { next() } }
next()
dispatchMain()
