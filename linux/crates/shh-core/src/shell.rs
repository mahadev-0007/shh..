//! Builds the single remote-command argv element handed to `ssh -t`.
//! Ported line for line from the Mac app's Shell.swift: the two apps must
//! produce the same string for the same project.
use crate::env;
use crate::meta::{AgentDef, DEFAULT_SHELL};

/// Single-quote for sh. Applied recursively, so a quoted script can be safely
/// embedded inside another quoted script.
pub fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// The shell expands a leading ~ before quoting would apply, so splice $HOME in.
pub fn quote_path(path: &str) -> String {
    if path == "~" {
        return "\"$HOME\"".into();
    }
    if let Some(rest) = path.strip_prefix("~/") {
        return format!("\"$HOME\"/{}", quote(rest));
    }
    quote(path)
}

pub fn is_safe(s: &str) -> bool {
    !s.contains('\0') && !s.contains('\n') && !s.contains('\r')
}

/// Where tmux lives on the *server* when it isn't on a bare PATH.
pub const TMUX_PATHS: &str = "/opt/homebrew/bin/tmux /usr/local/bin/tmux /opt/local/bin/tmux";

fn keep_shell(agent: Option<&AgentDef>) -> bool {
    agent.map(|a| a.keep_shell).unwrap_or(true)
}

/// A human-readable version of what a project will run.
pub fn preview(target: &str, path: Option<&str>, agent: Option<&AgentDef>, durable: bool) -> String {
    let mut inner: Vec<String> = Vec::new();
    if let Some(p) = path.filter(|p| !p.is_empty()) {
        inner.push(format!("cd {p}"));
    }
    let command = agent.map(|a| a.command.trim_matches(' ')).unwrap_or("");
    if !command.is_empty() {
        inner.push(command.to_string());
    }
    if keep_shell(agent) {
        inner.push("exec $SHELL -l".into());
    }
    let wrapper = agent.map(|a| a.shell.as_str()).unwrap_or(DEFAULT_SHELL);
    let run = format!("{wrapper} '{}'", inner.join("; "));
    if durable {
        format!("ssh -t {target}\n  tmux new-session -A -s <project> -- {run}")
    } else {
        format!("ssh -t {target}\n  {run}")
    }
}

/// Wrap a command so it runs inside a named tmux session. `new-session -A`
/// attaches if it exists, otherwise creates — which is the whole feature.
pub fn tmux_wrap(inner: &str, name: &str, cwd: Option<&str>) -> String {
    let mut parts: Vec<String> =
        vec!["\"$t\"".into(), "-u".into(), "new-session".into(), "-A".into(), "-s".into(), quote(name)];
    if let Some(c) = cwd.filter(|c| !c.is_empty()) {
        parts.push("-c".into());
        parts.push(quote_path(c));
    }
    parts.push("--".into());
    let after = r"\; set-option -q mouse on";
    let script = format!(
        "t=$(command -v tmux 2>/dev/null); \
         for c in {TMUX_PATHS}; do [ -z \"$t\" ] && [ -x \"$c\" ] && t=$c; done; \
         if [ -n \"$t\" ]; then \
         \"$t\" set-option -g allow-passthrough on >/dev/null 2>&1; \
         exec {} {inner} {after}; fi; \
         exec {inner}",
        parts.join(" ")
    );
    // sh explicitly: the login shell on the far side may not be POSIX
    format!("exec sh -c {}", quote(&script))
}

/// `voice_bin`: when voice input is on, the directory holding the arecord shim,
/// put first on the session's PATH.
pub fn remote_script(
    path: Option<&str>,
    agent: Option<&AgentDef>,
    durable_name: Option<&str>,
    voice_bin: Option<&str>,
) -> Option<String> {
    let mut inner: Vec<String> = Vec::new();

    if let Some(p) = path.filter(|p| !p.is_empty()) {
        if !is_safe(p) {
            return None;
        }
        // a failed cd must not silently run the agent in $HOME
        inner.push(format!("cd -- {} || exit 1", quote_path(p)));
    }

    let command = agent.map(|a| a.command.trim_matches(' ')).unwrap_or("");
    if !command.is_empty() {
        if !is_safe(command) {
            return None;
        }
        if let Some(exe) = command.split(' ').find(|s| !s.is_empty()) {
            if !exe.starts_with('$') && !exe.contains('=') {
                let hint = format!(
                    "{exe} isn't on the PATH of this shell. \
                     Settings > Agents > Shell controls how it's launched \
                     (try adding -i, or give the full path)."
                );
                inner.push(format!(
                    "command -v {} >/dev/null 2>&1 || printf '\\033[33m%s\\033[0m\\n' {}",
                    quote(exe),
                    quote(&hint)
                ));
            }
        }
        // exec so the agent owns the pty directly and signals reach it
        inner.push(if keep_shell(agent) { command.to_string() } else { format!("exec {command}") });
    }

    if keep_shell(agent) {
        inner.push(format!("exec {} -l", env::string("SSHM_REMOTE_SHELL", "${SHELL:-/bin/sh}")));
    }

    if inner.is_empty() {
        return None;
    }
    if let Some(bin) = voice_bin {
        inner.insert(0, format!("PATH=\"{bin}:$PATH\"; export PATH"));
    }
    let script = inner.join("\n");
    let wrapper = agent.map(|a| a.shell.as_str()).unwrap_or(DEFAULT_SHELL);
    if !is_safe(wrapper) {
        return None;
    }
    let run = format!("{wrapper} {}", quote(&script));

    if let Some(name) = durable_name.filter(|n| is_safe(n)) {
        return Some(tmux_wrap(&run, name, path));
    }
    Some(format!("exec {run}"))
}

// MARK: Windows servers
//
// A Windows server's shell is cmd.exe or PowerShell, neither of which knows
// `exec` or `sh`. The script goes over as one base64 word that PowerShell
// decodes itself, so no shell on the way can take it apart. Ported from the
// Mac app's PowerShell.swift and Shell.windowsScript.

/// A single-quoted PowerShell string. The curly quotes count as quotes to its
/// parser too, so they are doubled as well.
pub fn ps_quote(s: &str) -> String {
    let mut out = String::from("'");
    for ch in s.chars() {
        if matches!(ch, '\'' | '\u{2018}' | '\u{2019}' | '\u{201A}' | '\u{201B}') {
            out.push(ch);
        }
        out.push(ch);
    }
    out.push('\'');
    out
}

fn starts_with_drive(s: &str) -> bool {
    let c: Vec<char> = s.chars().take(3).collect();
    if c.len() < 2 || !c[0].is_ascii_alphabetic() || c[1] != ':' {
        return false;
    }
    c.len() == 2 || c[2] == '\\' || c[2] == '/'
}

/// The way Windows spells a path: `C:\Users\me\app`. Takes any spelling,
/// including the `/C:/Users/me/app` that sftp uses.
pub fn ps_native_path(p: &str) -> String {
    let mut s = p.replace('/', "\\");
    if s.starts_with('\\') && starts_with_drive(&s[1..]) {
        s.remove(0);
    }
    // "C:" alone means "wherever I last was on C:", not its top folder
    if s.chars().count() == 2 && starts_with_drive(&s) {
        s.push('\\');
    }
    s
}

/// A path as a PowerShell expression. A leading `~` becomes `$HOME`.
pub fn ps_path_expr(p: &str) -> String {
    let n = ps_native_path(p);
    if n == "~" || n == "~\\" {
        return "$HOME".into();
    }
    if let Some(rest) = n.strip_prefix("~\\") {
        return format!("(Join-Path $HOME {})", ps_quote(rest));
    }
    ps_quote(&n)
}

/// The command line that runs a PowerShell script, whatever the server's
/// default shell is.
pub fn ps_command(script: &str, flags: &[&str]) -> String {
    use base64::Engine;
    let bytes: Vec<u8> = script.encode_utf16().flat_map(|u| u.to_le_bytes()).collect();
    let mut parts: Vec<String> = vec!["powershell".into(), "-NoLogo".into()];
    parts.extend(flags.iter().map(|f| f.to_string()));
    parts.extend([
        "-OutputFormat".into(),
        "Text".into(),
        "-EncodedCommand".into(),
        base64::engine::general_purpose::STANDARD.encode(bytes),
    ]);
    parts.join(" ")
}

/// The way sftp spells a Windows path: `/C:/Users/me/app`. Slashes only, so
/// the file browser can take it apart like any other path, and `/` is left
/// free to mean "the list of drives".
pub fn ps_slash_path(p: &str) -> String {
    let mut s = p.replace('\\', "/");
    if starts_with_drive(&s) {
        s.insert(0, '/');
    }
    while s.chars().count() > 1 && s.ends_with('/') {
        s.pop();
    }
    s
}

/// Goes first in every script that is read by the app rather than a person.
/// Without it PowerShell reports its start-up progress as XML on stderr and
/// writes file names in the machine's legacy code page.
pub const PS_PRELUDE: &str = "$ProgressPreference='SilentlyContinue';\
$u=New-Object Text.UTF8Encoding $false;\
[Console]::OutputEncoding=$u;[Console]::InputEncoding=$u;$OutputEncoding=$u;";

/// A script that runs to the end and prints what the app reads. A failure is
/// one line on stderr and a non-zero exit.
pub fn ps_utility(body: &str) -> String {
    ps_command(
        &format!(
            "{PS_PRELUDE}$ErrorActionPreference='Stop';\
             try{{{body}}}catch{{[Console]::Error.WriteLine($_.Exception.Message);exit 1}};exit 0"
        ),
        &["-NoProfile", "-NonInteractive"],
    )
}

/// What a Windows server prints when it is handed the script for a Unix one.
pub const WINDOWS_TELL: &str = "'exec' is not recognized";

/// `remote_script` for a Windows server: go to the folder, run the agent, and
/// stay at a PowerShell prompt afterwards when the agent keeps its shell.
/// There is no tmux there, so nothing durable.
pub fn windows_script(path: Option<&str>, agent: Option<&AgentDef>) -> Option<String> {
    let keep = keep_shell(agent);
    let mut lines: Vec<String> = Vec::new();
    if let Some(p) = path.filter(|p| !p.is_empty()) {
        if !is_safe(p) {
            return None;
        }
        // a failed cd must not run the agent somewhere else: stop there, at a
        // prompt when the agent keeps its shell, so the reason stays on screen
        lines.push(format!(
            "try {{ Set-Location -LiteralPath {} -ErrorAction Stop }} \
             catch {{ Write-Host $_.Exception.Message -ForegroundColor Red; {} }}",
            ps_path_expr(p),
            if keep { "return" } else { "exit 1" }
        ));
    }
    let command = agent.map(|a| a.command.trim_matches(' ')).unwrap_or("");
    if !command.is_empty() {
        if !is_safe(command) {
            return None;
        }
        if let Some(exe) = command.split(' ').find(|s| !s.is_empty()) {
            if !exe.starts_with('$') && !exe.starts_with('&') && !exe.contains('=') {
                let hint = format!(
                    "{exe} isn't on the PATH of this server. Install it there, \
                     or give its full path in Settings > Agents."
                );
                lines.push(format!(
                    "if (-not (Get-Command {} -ErrorAction SilentlyContinue)) \
                     {{ Write-Host {} -ForegroundColor Yellow }}",
                    ps_quote(exe),
                    ps_quote(&hint)
                ));
            }
        }
        lines.push(command.to_string());
        if !keep {
            lines.push("exit $LASTEXITCODE".into());
        }
    }
    if lines.is_empty() {
        return None;
    }
    // -NoExit is "drop to a prompt afterwards"; the profile loads, as it
    // would in a window opened on the machine itself
    let flags: &[&str] = if keep { &["-NoExit"] } else { &[] };
    Some(ps_command(&lines.join("\n"), flags))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn agent(cmd: &str, keep: bool) -> AgentDef {
        AgentDef {
            id: "x".into(),
            name: "x".into(),
            icon: None,
            command: cmd.into(),
            shell: "${SHELL:-/bin/sh} -lc".into(),
            keep_shell: keep,
            builtin: false,
        }
    }

    #[test]
    fn quoting() {
        assert_eq!(quote("it's"), "'it'\\''s'");
        assert_eq!(quote_path("~"), "\"$HOME\"");
        assert_eq!(quote_path("~/a b"), "\"$HOME\"/'a b'");
        assert_eq!(quote_path("/srv/x"), "'/srv/x'");
    }

    #[test]
    fn plain_script_matches_the_mac_app() {
        let a = agent("claude", true);
        let s = remote_script(Some("~/proj"), Some(&a), None, None).unwrap();
        let inner = "cd -- \"$HOME\"/'proj' || exit 1\n\
            command -v 'claude' >/dev/null 2>&1 || printf '\\033[33m%s\\033[0m\\n' \
            'claude isn'\\''t on the PATH of this shell. Settings > Agents > Shell controls \
            how it'\\''s launched (try adding -i, or give the full path).'\n\
            claude\n\
            exec ${SHELL:-/bin/sh} -l";
        assert_eq!(s, format!("exec ${{SHELL:-/bin/sh}} -lc {}", quote(inner)));
    }

    #[test]
    fn exec_when_not_keeping_a_shell() {
        let a = agent("htop", false);
        let s = remote_script(None, Some(&a), None, None).unwrap();
        assert!(s.contains("\nexec htop'"));
        assert!(!s.contains("-l'"));
    }

    #[test]
    fn unsafe_input_is_refused() {
        let a = agent("a\nb", true);
        assert!(remote_script(None, Some(&a), None, None).is_none());
        assert!(remote_script(Some("x\ny"), None, None, None).is_none());
    }

    #[test]
    fn durable_wraps_in_tmux() {
        let a = agent("claude", true);
        let s = remote_script(Some("/srv/x"), Some(&a), Some("shh-x-1-abcd"), None).unwrap();
        assert!(s.starts_with("exec sh -c '"));
        assert!(s.contains("new-session -A -s"));
        assert!(s.contains("set-option -q mouse on"));
    }

    #[cfg(unix)]
    #[test]
    fn it_actually_runs_under_sh() {
        // The quoting is only right if a real shell agrees.
        let a = agent("echo it\\'s-ok", false);
        let s = remote_script(Some("/"), Some(&a), None, None).unwrap();
        let out = std::process::Command::new("sh")
            .arg("-c")
            .arg(&s)
            .env("SHELL", "/bin/sh")
            .output()
            .unwrap();
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "it's-ok");
    }

    fn decode(cmd: &str) -> String {
        use base64::Engine;
        let b64 = cmd.rsplit(' ').next().unwrap();
        let bytes = base64::engine::general_purpose::STANDARD.decode(b64).unwrap();
        let units: Vec<u16> = bytes.chunks(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect();
        String::from_utf16(&units).unwrap()
    }

    #[test]
    fn powershell_quoting_and_paths() {
        assert_eq!(ps_quote("it's"), "'it''s'");
        assert_eq!(ps_native_path("/C:/Users/me/app"), "C:\\Users\\me\\app");
        assert_eq!(ps_native_path("C:"), "C:\\");
        assert_eq!(ps_path_expr("~"), "$HOME");
        assert_eq!(ps_path_expr("~/a b"), "(Join-Path $HOME 'a b')");
        assert_eq!(ps_path_expr("C:\\x"), "'C:\\x'");
    }

    #[test]
    fn windows_paths_the_way_sftp_spells_them() {
        assert_eq!(ps_slash_path("C:\\Users\\me"), "/C:/Users/me");
        assert_eq!(ps_slash_path("C:\\"), "/C:");
        assert_eq!(ps_native_path("/C:"), "C:\\");
        let u = decode(&ps_utility("'x'"));
        assert!(u.starts_with("$ProgressPreference='SilentlyContinue';$u=New-Object"));
        assert!(u.ends_with("try{'x'}catch{[Console]::Error.WriteLine($_.Exception.Message);exit 1};exit 0"));
    }

    #[test]
    fn windows_script_has_no_sh_in_it() {
        let a = agent("claude", true);
        let s = windows_script(Some("C:\\Users\\me\\proj"), Some(&a)).unwrap();
        assert!(s.starts_with("powershell -NoLogo -NoExit -OutputFormat Text -EncodedCommand "));
        assert!(!s.contains("exec"));
        let script = decode(&s);
        assert!(script.contains("Set-Location -LiteralPath 'C:\\Users\\me\\proj'"));
        assert!(script.ends_with("\nclaude"));
    }

    #[test]
    fn windows_script_exits_with_the_agent_when_no_shell_is_kept() {
        let a = agent("htop", false);
        let s = windows_script(None, Some(&a)).unwrap();
        assert!(!s.contains("-NoExit"));
        assert!(decode(&s).ends_with("htop\nexit $LASTEXITCODE"));
        assert!(windows_script(None, None).is_none());
        assert!(windows_script(Some("a\nb"), None).is_none());
    }
}
