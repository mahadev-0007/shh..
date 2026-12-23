import Foundation

/// What kind of machine is on the far side. It decides the language every
/// remote script is written in.
enum RemoteOS: String {
    case posix, windows
}

/// What a server can do, discovered once and remembered for the session.
///
/// Durable sessions need tmux on the far side. Rather than assume it, probe on
/// first connect over the control socket that is already open, and fall back to
/// a plain session when it isn't there.
enum ServerCapabilities {
    private static var tmux: [String: Bool] = [:]
    private static var probing: Set<String> = []

    // MARK: - operating system

    private static var systems: [String: RemoteOS] = [:]
    private static var waiting: [String: [(RemoteOS?) -> Void]] = [:]
    private static let defaultsKey = "serverOS.v2"
    private static let oldDefaultsKey = "serverOS"

    /// Answers saved by 1.6.0 and 1.6.1 can't all be trusted: a login that
    /// failed was written down as "not Windows", and nothing asked again.
    /// Keep the Windows ones, which were only ever recorded from the server's
    /// own reply, and let every other server be asked once more.
    private static let saved: [String: String] = {
        let d = UserDefaults.standard
        if let now = d.dictionary(forKey: defaultsKey) as? [String: String] { return now }
        let old = d.dictionary(forKey: oldDefaultsKey) as? [String: String] ?? [:]
        let kept = old.filter { $0.value == RemoteOS.windows.rawValue }
        d.set(kept, forKey: defaultsKey)
        return kept
    }()

    /// nil until the server has been asked once. The answer is kept between
    /// runs, so only the very first connection to a server waits for it.
    static func os(_ server: Server) -> RemoteOS? {
        let k = key(server)
        if let known = systems[k] { return known }
        let os = saved[k].flatMap(RemoteOS.init(rawValue:))
        if let os { systems[k] = os }
        return os
    }

    /// A session sent an sh script and the far side answered that it has no
    /// `exec`: that is cmd.exe or PowerShell talking, whatever was believed.
    static func foundWindows(_ server: Server) { remember(.windows, for: server) }

    static func isWindows(_ server: Server) -> Bool { os(server) == .windows }

    private static func remember(_ os: RemoteOS, for server: Server) {
        let k = key(server)
        guard systems[k] != os else { return }
        systems[k] = os
        var all = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? saved
        all[k] = os.rawValue
        UserDefaults.standard.set(all, forKey: defaultsKey)
    }

    /// `cmd /c ver` is the one question both families answer differently and
    /// harmlessly: Windows prints its version under cmd.exe and PowerShell
    /// alike, and everything else has no `cmd` to run.
    private static let osProbe = "cmd /c ver"

    private static func read(_ result: Result<String, Error>) -> RemoteOS? {
        switch result {
        case .success(let out):
            return out.contains("Windows") ? .windows : .posix
        case .failure(let e):
            // Only a shell saying it has no `cmd` proves this is not Windows.
            // Every other failure is the connection's: ssh could not get in
            // (255), or sshpass gave up on a wrong password or a host key
            // nobody has accepted yet (1 to 6). Those say nothing about the
            // server, and guessing here sent sh scripts to Windows machines.
            guard case RemoteExec.RemoteError.exited(let code, let said) = e else { return nil }
            let text = said.lowercased()
            let noSuchCommand = code == 127 || text.contains("not found")
                || text.contains("unknown command")
            return noSuchCommand ? .posix : nil
        }
    }

    /// The server's system: at once when known, otherwise after asking it.
    /// Calls back on the main queue, with nil when it could not be reached.
    static func resolveOS(_ server: Server, controlPath: String? = nil,
                          completion: @escaping (RemoteOS?) -> Void) {
        if let known = os(server) { completion(known); return }
        let k = key(server)
        if waiting[k] != nil { waiting[k]?.append(completion); return }
        waiting[k] = [completion]
        // ControlMaster=no: ride a connection that is already up, but don't
        // become the master, so a session opened next owns its own link
        let args = ["-p", server.port]
            + RemoteExec.options(for: server,
                                 controlPath: controlPath ?? RemoteExec.controlPath(for: server),
                                 master: false)
            + [server.target, osProbe]
        RemoteExec.run(Tools.ssh, args: args, password: server.password) { result in
            let found = read(result)
            if let found { remember(found, for: server) }
            let callbacks = waiting.removeValue(forKey: k) ?? []
            callbacks.forEach { $0(found) }
        }
    }

    // MARK: - tmux

    /// nil while unknown — callers should treat unknown as "probably yes" and
    /// let the remote script degrade gracefully, rather than block on a probe.
    static func hasTmux(_ server: Server) -> Bool? {
        isWindows(server) ? false : tmux[key(server)]
    }

    /// Run once a session is up, over its control socket. Checks the system
    /// again as well: a remembered answer goes stale when a machine is rebuilt.
    static func probe(_ server: Server, controlPath: String) {
        let k = key(server)
        guard tmux[k] == nil, !probing.contains(k) else { return }
        probing.insert(k)

        let mux = ["-S", controlPath, "-o", "BatchMode=yes", server.target]
        RemoteExec.run(Tools.ssh, args: mux + [osProbe], password: nil) { result in
            if let found = read(result) { remember(found, for: server) }
            guard os(server) != .windows else {
                probing.remove(k)
                tmux[k] = false
                return
            }
            // same search as the session wrapper, so the two agree
            let script = "command -v tmux >/dev/null 2>&1 && echo yes && exit; "
                + "for c in \(Shell.tmuxPaths); do [ -x \"$c\" ] && echo yes && exit; done; "
                + "echo no"
            RemoteExec.run(Tools.ssh, args: mux + ["sh -c " + Shell.quote(script)],
                           password: nil) { result in
                probing.remove(k)
                // a failed probe proves nothing about tmux, only about the
                // socket, so don't cache a negative in that case
                guard case .success(let out) = result else { return }
                tmux[k] = out.trimmingCharacters(in: .whitespacesAndNewlines) == "yes"
            }
        }
    }

    private static func key(_ s: Server) -> String { "\(s.target):\(s.port)" }
}
