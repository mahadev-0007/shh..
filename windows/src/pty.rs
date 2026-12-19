//! One ssh session on a pseudo-terminal (ConPTY on Windows). The window owns
//! the terminal emulator and the reconnect clock; this side owns the process.
use crate::model::{self, AppState};
use base64::Engine;
use portable_pty::{native_pty_system, ChildKiller, CommandBuilder, MasterPty, PtySize};
use serde::{Deserialize, Serialize};
use shh_core::meta::{AgentDef, AppSettings};
use shh_core::server::Server;
use shh_core::{env, shell, slug, tools};
use std::io::{Read, Write};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;
use tauri::{AppHandle, Emitter, Manager, State};

#[derive(Clone)]
pub struct LaunchSpec {
    pub server: Server,
    pub path: Option<String>,
    pub agent: Option<AgentDef>,
    pub title: String,
    pub project_id: Option<String>,
    /// Attach to this existing tmux session instead of deriving a name.
    pub tmux_name: Option<String>,
}

type SharedWriter = Arc<Mutex<Box<dyn Write + Send>>>;

/// A program running on a pseudo-terminal.
pub struct Pty {
    /// None once the program has exited and the terminal is closed.
    master: Mutex<Option<Box<dyn MasterPty + Send>>>,
    writer: SharedWriter,
    killer: Mutex<Box<dyn ChildKiller + Send + Sync>>,
}

impl Pty {
    /// Start `cmd`. `on_data` gets every chunk of output, on a thread of its
    /// own; `on_exit` gets the exit code once, after the last chunk. A saved
    /// `password` is typed at the first password prompt.
    pub fn spawn(
        cmd: CommandBuilder,
        size: PtySize,
        password: Option<String>,
        mut on_data: impl FnMut(&[u8]) + Send + 'static,
        on_exit: impl FnOnce(i32) + Send + 'static,
    ) -> Result<Arc<Pty>, String> {
        let pair = native_pty_system()
            .openpty(size)
            .map_err(|e| format!("could not open a terminal: {e}"))?;
        let mut child = pair.slave.spawn_command(cmd).map_err(|e| e.to_string())?;
        drop(pair.slave);
        let mut reader = pair.master.try_clone_reader().map_err(|e| e.to_string())?;
        let writer: SharedWriter =
            Arc::new(Mutex::new(pair.master.take_writer().map_err(|e| e.to_string())?));
        let pty = Arc::new(Pty {
            master: Mutex::new(Some(pair.master)),
            writer: writer.clone(),
            killer: Mutex::new(child.clone_killer()),
        });

        // output, answering the password prompt on the way past
        let (done_tx, done_rx) = mpsc::channel::<()>();
        let mut fill = Autofill::new(password);
        std::thread::spawn(move || {
            let mut buf = [0u8; 16 * 1024];
            loop {
                match reader.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if let Some(pass) = fill.feed(&buf[..n]) {
                            let mut w = writer.lock().unwrap();
                            let _ = w.write_all(format!("{pass}\r").as_bytes());
                            let _ = w.flush();
                        }
                        on_data(&buf[..n]);
                    }
                }
            }
            let _ = done_tx.send(());
        });

        // exit. ConPTY keeps its output pipe open until the console is closed,
        // so close it once the program is gone and let the reader drain; the
        // wait is bounded in case something else still holds the terminal.
        let me = pty.clone();
        std::thread::spawn(move || {
            let code = child.wait().map(|s| s.exit_code() as i32).unwrap_or(-1);
            let master = me.master.lock().unwrap().take();
            drop(master);
            let _ = done_rx.recv_timeout(Duration::from_secs(2));
            on_exit(code);
        });
        Ok(pty)
    }

    pub fn write(&self, data: &[u8]) {
        let mut w = self.writer.lock().unwrap();
        let _ = w.write_all(data);
        let _ = w.flush();
    }

    pub fn resize(&self, size: PtySize) {
        if let Some(m) = self.master.lock().unwrap().as_ref() {
            let _ = m.resize(size);
        }
    }

    pub fn kill(&self) {
        let _ = self.killer.lock().unwrap().kill();
    }
}

pub struct Session {
    pub id: String,
    pub spec: LaunchSpec,
    pub ordinal: usize,
    pub control_path: String,
    pub tmux_name: Mutex<Option<String>>,
    /// The running ssh and which launch it belongs to.
    live: Mutex<Option<(u64, Arc<Pty>)>>,
    generation: AtomicU64,
    closed: AtomicBool,
}

#[derive(Clone, Serialize)]
struct DataEvent {
    id: String,
    data: String,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct ExitEvent {
    id: String,
    code: i32,
    detail: Option<String>,
    /// A dropped link, as opposed to the far side ending the session.
    transport: bool,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct TmuxEvent {
    id: String,
    tmux_name: Option<String>,
}

/// Types the saved password when ssh asks for it, which is all `sshpass`
/// does. There is no sshpass on Windows, and answering in the terminal (not
/// through SSH_ASKPASS) leaves a host-key question visible for you to answer.
///
/// It answers one prompt, and only near the start of the connection: a second
/// prompt means the password was wrong, and anything later is the far side.
struct Autofill {
    password: Option<String>,
    seen: usize,
    tail: Vec<u8>,
}

impl Autofill {
    const WINDOW: usize = 16 * 1024;

    fn new(password: Option<String>) -> Self {
        Autofill { password, seen: 0, tail: Vec::new() }
    }

    fn feed(&mut self, chunk: &[u8]) -> Option<String> {
        self.password.as_ref()?;
        self.seen += chunk.len();
        if self.seen > Self::WINDOW {
            self.password = None;
            return None;
        }
        self.tail.extend_from_slice(chunk);
        if self.tail.len() > 512 {
            let cut = self.tail.len() - 512;
            self.tail.drain(..cut);
        }
        let text = strip_escapes(&String::from_utf8_lossy(&self.tail)).to_lowercase();
        if text.trim_end().ends_with("password:") {
            return self.password.take();
        }
        None
    }
}

/// Drop terminal escape sequences; ConPTY wraps even a plain prompt in them.
fn strip_escapes(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c != '\x1b' {
            out.push(c);
            continue;
        }
        match chars.next() {
            // CSI: parameters, then one final byte in @..~
            Some('[') => {
                for c in chars.by_ref() {
                    if ('@'..='~').contains(&c) {
                        break;
                    }
                }
            }
            // OSC: up to BEL or ST
            Some(']') => {
                while let Some(c) = chars.next() {
                    if c == '\x07' {
                        break;
                    }
                    if c == '\x1b' {
                        chars.next();
                        break;
                    }
                }
            }
            // two-byte sequences, and charset selection which carries one more
            Some('(') | Some(')') => {
                chars.next();
            }
            _ => {}
        }
    }
    out
}

fn exit_detail(code: i32) -> Option<String> {
    Some(match code {
        0 => return None,
        255 => "ssh lost the connection or could not reach the host".into(),
        127 => "command not found on the server".into(),
        c => format!("exit {c}"),
    })
}

fn size(cols: u16, rows: u16) -> PtySize {
    PtySize { rows: rows.max(2), cols: cols.max(2), pixel_width: 0, pixel_height: 0 }
}

impl Session {
    pub fn title(&self) -> String {
        if self.ordinal > 1 {
            format!("{} #{}", self.spec.title, self.ordinal)
        } else {
            self.spec.title.clone()
        }
    }

    pub fn is_live(&self) -> bool {
        self.live.lock().unwrap().is_some()
    }

    /// The tmux session this one lives in on the server, if any.
    fn durable_name(&self, settings: &AppSettings) -> Option<String> {
        if let Some(n) = &self.spec.tmux_name {
            return Some(n.clone());
        }
        let pid = self.spec.project_id.as_ref()?;
        if !settings.durable_sessions
            || shh_remote::capabilities::has_tmux(&self.spec.server) == Some(false)
        {
            return None;
        }
        let short: String = pid.chars().take(4).collect::<String>().to_lowercase();
        Some(format!("shh-{}-{}-{}", slug::make(&self.spec.title), self.ordinal, short))
    }

    /// The ssh argument list: the Ubuntu app's, minus connection sharing where
    /// this machine's ssh cannot do it. Also returns a line to show first.
    fn arguments(&self, settings: &AppSettings) -> (Vec<String>, Option<&'static str>) {
        let server = &self.spec.server;
        let mut args: Vec<String> = vec![
            "-p".into(), server.port.clone(),
            "-o".into(), format!("ServerAliveInterval={}", env::string("SSHM_ALIVE_INTERVAL", "10")),
            "-o".into(), format!("ServerAliveCountMax={}", env::string("SSHM_ALIVE_COUNT", "3")),
            "-o".into(), format!("ConnectTimeout={}", env::string("SSHM_CONNECT_TIMEOUT", "10")),
            "-o".into(), "TCPKeepAlive=yes".into(),
            "-o".into(), "LogLevel=ERROR".into(),
        ];
        if shh_remote::exec::multiplex() {
            args.extend([
                "-o".into(), "ControlMaster=auto".into(),
                "-o".into(), format!("ControlPath={}", self.control_path),
                "-o".into(),
                format!("ControlPersist={}", if settings.share_connection_per_server { "60" } else { "no" }),
            ]);
        }
        if server.auth == "key" {
            if !server.secret.is_empty() {
                args.extend([
                    "-i".into(), shh_core::paths::identity_path(&server.secret),
                    "-o".into(), "IdentitiesOnly=yes".into(),
                ]);
            }
        } else {
            // don't let ssh burn its auth attempts on agent keys first
            args.extend([
                "-o".into(), "PubkeyAuthentication=no".into(),
                "-o".into(), "PreferredAuthentications=password,keyboard-interactive".into(),
            ]);
        }

        let durable = self.durable_name(settings);
        *self.tmux_name.lock().unwrap() = durable.clone();
        let has_work = self.spec.path.is_some()
            || self.spec.agent.as_ref().map(|a| !a.command.is_empty()).unwrap_or(false);
        let script = if self.spec.tmux_name.is_some() && !has_work {
            // attaching to a session someone left running
            durable
                .as_deref()
                .filter(|n| shell::is_safe(n))
                .map(|n| shell::tmux_wrap(&format!("{} -l", "${SHELL:-/bin/sh}"), n, None))
        } else {
            shell::remote_script(self.spec.path.as_deref(), self.spec.agent.as_ref(), durable.as_deref(), None)
        };
        let mut note = None;
        match script {
            // A remote command needs an explicit pty: without -t, full-screen
            // agents either refuse to start or render garbage.
            Some(script) => args.extend(["-t".into(), server.target(), script]),
            None => {
                args.push(server.target());
                if has_work {
                    note = Some(
                        "\x1b[33mThat path or command can't be sent safely \
                         (newlines aren't allowed) — opening a plain shell.\x1b[0m\r\n\r\n",
                    );
                }
            }
        }
        (args, note)
    }

    fn emit_text(&self, app: &AppHandle, text: &str) {
        let data = base64::engine::general_purpose::STANDARD.encode(text.as_bytes());
        let _ = app.emit("pty-data", DataEvent { id: self.id.clone(), data });
    }

    fn launch(self: &Arc<Self>, app: &AppHandle, cols: u16, rows: u16) -> Result<(), String> {
        if self.closed.load(Ordering::SeqCst) || self.is_live() {
            return Ok(());
        }
        let settings = app.state::<AppState>().meta().settings;
        let (args, note) = self.arguments(&settings);
        if let Some(note) = note {
            self.emit_text(app, note);
        }
        let _ = app.emit(
            "session-tmux",
            TmuxEvent { id: self.id.clone(), tmux_name: self.tmux_name.lock().unwrap().clone() },
        );

        let mut cmd = CommandBuilder::new(tools::ssh());
        cmd.args(&args);
        cmd.env("TERM", env::remote_term());
        cmd.cwd(shh_core::paths::home());

        // Hold the lock across the spawn so the exit callback, which also takes
        // it, cannot run before this launch is recorded.
        let mut live = self.live.lock().unwrap();
        let generation = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
        let (id, out) = (self.id.clone(), app.clone());
        let (me, out2) = (self.clone(), app.clone());
        let pty = Pty::spawn(
            cmd,
            size(cols, rows),
            self.spec.server.password(),
            move |chunk| {
                let data = base64::engine::general_purpose::STANDARD.encode(chunk);
                let _ = out.emit("pty-data", DataEvent { id: id.clone(), data });
            },
            move |code| {
                {
                    let mut live = me.live.lock().unwrap();
                    if matches!(live.as_ref(), Some((g, _)) if *g == generation) {
                        *live = None;
                    }
                }
                if me.closed.load(Ordering::SeqCst) {
                    return;
                }
                let _ = out2.emit(
                    "pty-exit",
                    ExitEvent { id: me.id.clone(), code, detail: exit_detail(code), transport: code == 255 },
                );
            },
        )
        .map_err(|e| format!("could not start ssh: {e}"))?;
        *live = Some((generation, pty));
        drop(live);

        // Durable sessions need tmux on the far side. Find out once per server;
        // the remote script already falls back to a plain session without it.
        if self.spec.project_id.is_some() && settings.durable_sessions {
            let (me, out) = (self.clone(), app.clone());
            std::thread::spawn(move || {
                if shh_remote::capabilities::has_tmux(&me.spec.server).is_none() {
                    // give the session's own login a head start
                    std::thread::sleep(Duration::from_secs(3));
                    shh_remote::capabilities::probe_with(&me.spec.server, &me.control_path);
                }
                if shh_remote::capabilities::has_tmux(&me.spec.server) == Some(false)
                    && me.spec.tmux_name.is_none()
                {
                    *me.tmux_name.lock().unwrap() = None;
                    let _ = out.emit("session-tmux", TmuxEvent { id: me.id.clone(), tmux_name: None });
                }
            });
        }
        Ok(())
    }

    fn write(&self, data: &[u8]) {
        let pty = self.live.lock().unwrap().as_ref().map(|(_, p)| p.clone());
        if let Some(p) = pty {
            p.write(data);
        }
    }

    fn resize(&self, cols: u16, rows: u16) {
        let pty = self.live.lock().unwrap().as_ref().map(|(_, p)| p.clone());
        if let Some(p) = pty {
            p.resize(size(cols, rows));
        }
    }

    /// Stop for good: the tab is closing. A durable session keeps running in
    /// tmux on the server; only this end goes away.
    pub fn terminate(&self) {
        self.closed.store(true, Ordering::SeqCst);
        let live = self.live.lock().unwrap().take();
        if let Some((_, p)) = live {
            p.kill();
        }
    }
}

pub fn terminate_all(app: &AppHandle) {
    let sessions: Vec<Arc<Session>> = app.state::<AppState>().sessions.lock().unwrap().drain(..).collect();
    for s in sessions {
        s.terminate();
    }
}

pub fn find(app: &AppHandle, id: &str) -> Option<Arc<Session>> {
    app.state::<AppState>().sessions.lock().unwrap().iter().find(|s| s.id == id).cloned()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum OpenRequest {
    /// `force` opens another tab even when the project already has a live one.
    Project { id: String, force: bool },
    Shell { server: String },
    Attach { server: String, tmux: String },
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionInfo {
    id: String,
    title: String,
    server: String,
    server_title: String,
    display: String,
    rgb: [u8; 3],
    project_id: Option<String>,
    /// True when this session can be picked up again after a dropped link.
    durable: bool,
    /// Set instead of everything above mattering: focus this existing tab.
    existing: bool,
}

fn info(s: &Session, file: &shh_core::meta::MetaFile, existing: bool) -> SessionInfo {
    let (r, g, b) = s.spec.server.rgb();
    SessionInfo {
        id: s.id.clone(),
        title: s.title(),
        server: s.spec.server.name.clone(),
        server_title: model::server_title(file, &s.spec.server),
        display: s.spec.server.display(),
        rgb: [r, g, b],
        project_id: s.spec.project_id.clone(),
        durable: s.spec.project_id.is_some() || s.spec.tmux_name.is_some(),
        existing,
    }
}

/// Register a session. The window starts it once its terminal has a size.
#[tauri::command]
pub fn open_session(state: State<'_, AppState>, request: OpenRequest) -> Result<SessionInfo, String> {
    let file = state.meta();
    let spec = match request {
        OpenRequest::Project { id, force } => {
            let p = file
                .projects
                .iter()
                .find(|p| p.id == id)
                .cloned()
                .ok_or("That project no longer exists")?;
            let server = model::find_server(&p.server)?;
            if !force {
                let sessions = state.sessions.lock().unwrap();
                if let Some(s) = sessions.iter().find(|s| s.spec.project_id.as_deref() == Some(id.as_str())) {
                    return Ok(info(s, &file, true));
                }
            }
            let _ = state.mutate(|f| {
                if let Some(x) = f.projects.iter_mut().find(|x| x.id == id) {
                    x.touch();
                }
            });
            LaunchSpec {
                server,
                path: Some(p.path.clone()),
                agent: file.agent(p.agent.as_deref()).cloned(),
                title: p.name.clone(),
                project_id: Some(p.id.clone()),
                tmux_name: None,
            }
        }
        OpenRequest::Shell { server } => {
            let server = model::find_server(&server)?;
            let title = model::server_title(&file, &server);
            LaunchSpec { server, path: None, agent: None, title, project_id: None, tmux_name: None }
        }
        OpenRequest::Attach { server, tmux } => {
            let server = model::find_server(&server)?;
            LaunchSpec {
                server,
                path: None,
                agent: None,
                title: tmux.clone(),
                project_id: None,
                tmux_name: Some(tmux),
            }
        }
    };

    let mut sessions = state.sessions.lock().unwrap();
    // tabs after the first for the same project are #2, #3, …
    let ordinal = match &spec.project_id {
        Some(pid) => {
            let used: Vec<usize> = sessions
                .iter()
                .filter(|s| s.spec.project_id.as_ref() == Some(pid))
                .map(|s| s.ordinal)
                .collect();
            (1..).find(|n| !used.contains(n)).unwrap_or(1)
        }
        None => 1,
    };
    let control_path = if file.settings.share_connection_per_server {
        shh_remote::exec::control_path(&spec.server)
    } else {
        format!(
            "{}/sshm-gui-{}-{}.sock",
            std::env::temp_dir().to_string_lossy().trim_end_matches('/'),
            shh_remote::exec::uid(),
            &shh_core::meta::new_id()[..8]
        )
    };
    let s = Arc::new(Session {
        id: shh_core::meta::new_id(),
        spec,
        ordinal,
        control_path,
        tmux_name: Mutex::new(None),
        live: Mutex::new(None),
        generation: AtomicU64::new(0),
        closed: AtomicBool::new(false),
    });
    sessions.push(s.clone());
    Ok(info(&s, &file, false))
}

/// Connect, or connect again after the link dropped.
#[tauri::command]
pub fn start_session(app: AppHandle, id: String, cols: u16, rows: u16) -> Result<(), String> {
    let s = find(&app, &id).ok_or("That session is closed")?;
    s.launch(&app, cols, rows)
}

#[tauri::command]
pub fn write_session(app: AppHandle, id: String, data: String) {
    if let Some(s) = find(&app, &id) {
        s.write(data.as_bytes());
    }
}

#[tauri::command]
pub fn resize_session(app: AppHandle, id: String, cols: u16, rows: u16) {
    if let Some(s) = find(&app, &id) {
        s.resize(cols, rows);
    }
}

#[tauri::command]
pub fn close_session(state: State<'_, AppState>, id: String) {
    let s = {
        let mut sessions = state.sessions.lock().unwrap();
        sessions.iter().position(|s| s.id == id).map(|i| sessions.remove(i))
    };
    if let Some(s) = s {
        s.terminate();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Run a shell one-liner on a real pseudo-terminal and collect what it
    /// printed and how it exited. On Windows this is ConPTY, the part of the
    /// app that only CI on a Windows machine can exercise.
    fn run_on_pty(script: &str, password: Option<&str>) -> (String, i32) {
        let mut cmd;
        #[cfg(windows)]
        {
            cmd = CommandBuilder::new("cmd.exe");
            cmd.args(["/V:ON", "/D", "/C", script]);
        }
        #[cfg(not(windows))]
        {
            cmd = CommandBuilder::new("/bin/sh");
            cmd.args(["-c", script]);
        }
        let (tx, rx) = mpsc::channel::<Result<Vec<u8>, i32>>();
        let tx2 = tx.clone();
        let pty = Pty::spawn(
            cmd,
            size(80, 24),
            password.map(String::from),
            move |chunk| {
                let _ = tx.send(Ok(chunk.to_vec()));
            },
            move |code| {
                let _ = tx2.send(Err(code));
            },
        )
        .expect("spawn");
        let mut out = Vec::new();
        let mut answered = false;
        loop {
            let got = rx.recv_timeout(Duration::from_secs(30)).unwrap_or_else(|_| {
                panic!("the program never exited; it printed {:?}", String::from_utf8_lossy(&out))
            });
            match got {
                Ok(chunk) => {
                    out.extend(chunk);
                    // ConPTY opens by asking the terminal where its cursor is
                    // and starts nothing until it hears back. In the app
                    // xterm.js answers; here the test has to.
                    if !answered && out.windows(4).any(|w| w == b"\x1b[6n") {
                        answered = true;
                        pty.write(b"\x1b[1;1R");
                    }
                }
                Err(code) => return (strip_escapes(&String::from_utf8_lossy(&out)), code),
            }
        }
    }

    #[test]
    fn pty_reports_output_then_exit_code() {
        #[cfg(windows)]
        let script = "echo hello from the pty& exit 7";
        #[cfg(not(windows))]
        let script = "echo hello from the pty; exit 7";
        let (out, code) = run_on_pty(script, None);
        assert!(out.contains("hello from the pty"), "{out:?}");
        assert_eq!(code, 7);
    }

    #[test]
    fn pty_password_prompt_is_answered() {
        #[cfg(windows)]
        let script = "set /p X=root@h's password: & echo got:!X!";
        #[cfg(not(windows))]
        let script = "printf \"root@h's password: \"; read X; echo got:$X";
        let (out, code) = run_on_pty(script, Some("hunter2"));
        assert!(out.contains("got:hunter2"), "{out:?}");
        assert_eq!(code, 0);
    }

    #[test]
    fn strips_what_conpty_adds() {
        assert_eq!(strip_escapes("\x1b[?25l\x1b[2J\x1b[Hroot@h's password: \x1b[?25h"), "root@h's password: ");
        assert_eq!(strip_escapes("\x1b]0;title\x07x\x1b]0;t\x1b\\y"), "xy");
    }

    #[test]
    fn answers_one_prompt_only() {
        let mut f = Autofill::new(Some("hunter2".into()));
        assert_eq!(f.feed(b"The authenticity of host 'h' can't be established.\r\n"), None);
        assert_eq!(f.feed(b"root@h's pass"), None);
        assert_eq!(f.feed(b"word: \x1b[?25h"), Some("hunter2".into()));
        // wrong password: ssh asks again, and that one is yours to answer
        assert_eq!(f.feed(b"\r\nPermission denied, please try again.\r\nroot@h's password: "), None);
    }

    #[test]
    fn keyboard_interactive_prompt() {
        let mut f = Autofill::new(Some("p".into()));
        assert_eq!(f.feed(b"(root@h) Password: "), Some("p".into()));
    }

    #[test]
    fn stops_listening_after_the_start() {
        let mut f = Autofill::new(Some("p".into()));
        assert_eq!(f.feed(&vec![b'x'; Autofill::WINDOW + 1]), None);
        assert_eq!(f.feed(b"password: "), None);
    }

    #[test]
    fn no_password_no_answer() {
        let mut f = Autofill::new(None);
        assert_eq!(f.feed(b"password: "), None);
    }
}
