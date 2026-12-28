//! What a server can do, discovered once and remembered for the app's lifetime.
//!
//! Durable sessions need tmux on the far side. Rather than assume it, probe on
//! first connect over the control socket that is already open, and fall back to
//! a plain session when it isn't there.

use crate::{exec, TMUX_PATHS};
use shh_core::server::Server;
use shh_core::{shell, tools};
use std::collections::{HashMap, HashSet};
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};

#[derive(Default)]
struct State {
    tmux: HashMap<String, bool>,
    probing: HashSet<String>,
    /// Servers found to run Windows. Kept on disk: the only way it is learnt
    /// is from a session that failed, which should happen once per server.
    windows: Option<HashSet<String>>,
    /// Servers that answered and are not Windows. Not kept: cheap to ask again.
    posix: HashSet<String>,
}

fn windows_file() -> std::path::PathBuf {
    shh_core::paths::config_dir().join("windows-servers")
}

fn windows_set(st: &mut State) -> &mut HashSet<String> {
    st.windows.get_or_insert_with(|| {
        std::fs::read_to_string(windows_file())
            .map(|t| t.lines().map(str::trim).filter(|l| !l.is_empty()).map(String::from).collect())
            .unwrap_or_default()
    })
}

/// True once a session to this server has shown it runs Windows. Such a
/// server gets a PowerShell script and no tmux.
pub fn is_windows(server: &Server) -> bool {
    let mut st = state().lock().unwrap();
    windows_set(&mut st).contains(&key(server))
}

/// Some(true) for Windows, Some(false) for anything else, None until a
/// server has been asked.
pub fn os_known(server: &Server) -> Option<bool> {
    let mut st = state().lock().unwrap();
    let k = key(server);
    if windows_set(&mut st).contains(&k) {
        return Some(true);
    }
    st.posix.contains(&k).then_some(false)
}

/// Ask the server what it is, the way the Mac app does: every Windows has
/// `cmd`, and `ver` names it. Blocking; call it from a worker thread. None
/// when the server could not be asked, which proves nothing either way.
pub fn ask_os(server: &Server, control_path: &str) -> Option<bool> {
    if let Some(known) = os_known(server) {
        return Some(known);
    }
    let mut args = vec!["-p".to_string(), server.port.clone()];
    args.extend(exec::options(server, control_path, true));
    args.push(server.target());
    args.push("cmd /c ver".into());
    let windows = match exec::run(&tools::ssh(), &args, server.password().as_deref(), None) {
        Ok(out) => out.contains("Windows"),
        // only "there is no such command" says this is not Windows; a refused
        // login or an unreachable host says nothing
        Err(exec::RemoteError::Exited(127, _)) => false,
        Err(exec::RemoteError::Exited(_, e))
            if e.contains("not found") || e.contains("unknown command") => false,
        Err(_) => return None,
    };
    if windows {
        found_windows(server);
    } else {
        state().lock().unwrap().posix.insert(key(server));
    }
    Some(windows)
}

/// Remember that this server runs Windows.
pub fn found_windows(server: &Server) {
    let mut st = state().lock().unwrap();
    let k = key(server);
    st.tmux.insert(k.clone(), false);
    let set = windows_set(&mut st);
    if set.insert(k) {
        let mut all: Vec<&str> = set.iter().map(String::as_str).collect();
        all.sort_unstable();
        let _ = std::fs::write(windows_file(), all.join("\n") + "\n");
    }
}

fn state() -> &'static Mutex<State> {
    static S: OnceLock<Mutex<State>> = OnceLock::new();
    S.get_or_init(Default::default)
}

fn key(s: &Server) -> String {
    format!("{}:{}", s.target(), s.port)
}

/// None while unknown — callers should treat unknown as "probably yes" and let
/// the remote script degrade gracefully, rather than block on a probe.
pub fn has_tmux(server: &Server) -> Option<bool> {
    state().lock().unwrap().tmux.get(&key(server)).copied()
}

/// Probe over the server's shared control socket. Blocking; call it from a
/// worker thread once the session's connection is up.
pub fn probe(server: &Server) {
    probe_with(server, &exec::control_path(server));
}

pub(crate) fn probe_script() -> String {
    // same search as the session wrapper, so the two agree
    format!("command -v tmux >/dev/null 2>&1 && echo yes && exit; for c in {TMUX_PATHS}; do [ -x \"$c\" ] && echo yes && exit; done; echo no")
}

/// Same, against an explicit socket (a session with connection sharing off).
pub fn probe_with(server: &Server, control_path: &str) {
    let k = key(server);
    {
        let mut st = state().lock().unwrap();
        // nothing to ask a Windows server: it has no sh and no tmux
        if windows_set(&mut st).contains(&k) {
            return;
        }
        if st.tmux.contains_key(&k) || !st.probing.insert(k.clone()) {
            return;
        }
    }
    // (found, ssh itself succeeded)
    let result: Option<(bool, bool)> = if exec::multiplex() {
        // ride the session's existing master: no second handshake
        Command::new(tools::ssh())
            .args(["-S", control_path, "-o", "BatchMode=yes", &server.target(),
                   &format!("sh -c {}", shell::quote(&probe_script()))])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .ok()
            .map(|o| (String::from_utf8_lossy(&o.stdout).trim() == "yes", o.status.success()))
    } else {
        // no socket to ride: a connection of its own
        exec::ssh_script(server, control_path, false, &probe_script())
            .ok()
            .map(|o| (o.trim() == "yes", true))
    };

    let mut st = state().lock().unwrap();
    st.probing.remove(&k);
    if let Some((found, ok)) = result {
        // a failed probe proves nothing about tmux, only about the socket, so
        // don't cache a negative in that case
        if found {
            st.tmux.insert(k, true);
        } else if ok {
            st.tmux.insert(k, false);
        }
    }
}
