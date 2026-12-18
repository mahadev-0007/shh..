import Foundation

/// Talking to a Windows server.
///
/// OpenSSH for Windows hands a remote command to cmd.exe or to PowerShell,
/// whichever the machine has as its default shell, and never to `sh`. Neither
/// understands the POSIX scripts the rest of the app sends. So every script
/// for Windows is written in PowerShell and sent as
/// `powershell -EncodedCommand <base64>`: that one command line means the same
/// thing to cmd.exe, to PowerShell and to a bash someone installed, and the
/// script needs no quoting for any of them.
public enum PowerShell {
    /// A single-quoted PowerShell string. The curly quotes count as quotes to
    /// its parser too, so they are doubled as well.
    public static func quote(_ s: String) -> String {
        var out = "'"
        for ch in s {
            if "'\u{2018}\u{2019}\u{201A}\u{201B}".contains(ch) { out.append(ch) }
            out.append(ch)
        }
        return out + "'"
    }

    /// "C:" or "C:\…" or "C:/…".
    static func startsWithDrive(_ s: String) -> Bool {
        let c = Array(s.prefix(3))
        guard c.count >= 2, c[0].isASCII, c[0].isLetter, c[1] == ":" else { return false }
        return c.count == 2 || c[2] == "\\" || c[2] == "/"
    }

    /// The way Windows spells a path: `C:\Users\me\app`. Takes any spelling,
    /// including the `/C:/Users/me/app` that sftp and the file browser use.
    public static func nativePath(_ p: String) -> String {
        var s = p.replacingOccurrences(of: "/", with: "\\")
        if s.hasPrefix("\\"), startsWithDrive(String(s.dropFirst())) { s.removeFirst() }
        // "C:" alone means "wherever I last was on C:", not its top folder
        if s.count == 2, startsWithDrive(s) { s += "\\" }
        return s
    }

    /// The way sftp spells a path: `/C:/Users/me/app`. Slashes only, so the
    /// file browser can take it apart like any other path, and `/` is left
    /// free to mean "the list of drives".
    public static func slashPath(_ p: String) -> String {
        var s = p.replacingOccurrences(of: "\\", with: "/")
        if startsWithDrive(s) { s = "/" + s }
        while s.count > 1, s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// The last name in a path, whichever way its separators lean.
    public static func lastComponent(_ p: String) -> String {
        let parts = p.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        return parts.last.map(String.init) ?? p
    }

    /// A path as a PowerShell expression. A leading `~` becomes `$HOME`.
    public static func pathExpr(_ p: String) -> String {
        let n = nativePath(p)
        if n == "~" || n == "~\\" { return "$HOME" }
        if n.hasPrefix("~\\") { return "(Join-Path $HOME \(quote(String(n.dropFirst(2)))))" }
        return quote(n)
    }

    /// Goes first in every script that is read by the app rather than a person.
    /// Without it PowerShell reports its start-up progress as XML on stderr
    /// and writes file names in the machine's legacy code page.
    public static let prelude =
        "$ProgressPreference='SilentlyContinue';"
        + "$u=New-Object Text.UTF8Encoding $false;"
        + "[Console]::OutputEncoding=$u;[Console]::InputEncoding=$u;$OutputEncoding=$u;"

    /// Where Claude Code installs itself, in case PATH hasn't caught up.
    public static let pathFallback =
        "$env:Path+=';'+(Join-Path $HOME '.local\\bin');"

    /// The command line that runs a script, whatever the server's shell is.
    public static func command(_ script: String, flags: [String] = ["-NoProfile", "-NonInteractive"])
        -> String {
        let data = script.data(using: .utf16LittleEndian) ?? Data()
        return (["powershell", "-NoLogo"] + flags
                + ["-OutputFormat", "Text", "-EncodedCommand", data.base64EncodedString()])
            .joined(separator: " ")
    }

    /// A script that runs to the end and prints what the app reads. A failure
    /// is one line on stderr and a non-zero exit.
    ///
    /// Exit codes can't say more than that: when PowerShell is the default
    /// shell, sshd runs this inside another PowerShell, which turns every
    /// failure into 1. Scripts that need to tell failures apart print a word.
    public static func utility(_ body: String) -> String {
        command(prelude + "$ErrorActionPreference='Stop';"
                + "try{\(body)}catch{[Console]::Error.WriteLine($_.Exception.Message);exit 1};exit 0")
    }

    /// Output with Windows line endings removed.
    public static func clean(_ out: String) -> String {
        out.replacingOccurrences(of: "\r\n", with: "\n")
    }
}
