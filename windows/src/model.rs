//! What the window shows and edits: servers.conf and sshm.json, through the
//! same code the Ubuntu app uses, so the three apps agree on every byte.
use crate::pty::Session;
use base64::Engine;
use serde::Deserialize;
use serde_json::{json, Value};
use shh_core::meta::{AgentDef, IconRef, MetaFile, Project, ServerMeta, Store};
use shh_core::server::{self, Server, PALETTE_NAMES};
use shh_core::{paths, shell, slug, tools};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use tauri::{AppHandle, Emitter, Manager, State};

pub struct AppState {
    pub store: Mutex<Store>,
    pub sessions: Mutex<Vec<Arc<Session>>>,
    pub reach: Mutex<HashMap<String, bool>>,
}

impl AppState {
    pub fn new() -> Self {
        let store = Store::load();
        shh_remote::exec::set_share_connection(store.file.settings.share_connection_per_server);
        AppState {
            store: Mutex::new(store),
            sessions: Mutex::new(Vec::new()),
            reach: Mutex::new(HashMap::new()),
        }
    }

    pub fn meta(&self) -> MetaFile {
        self.store.lock().unwrap().file.clone()
    }

    /// Change sshm.json and write it out.
    pub fn mutate(&self, f: impl FnOnce(&mut MetaFile)) -> Result<(), String> {
        let mut st = self.store.lock().unwrap();
        if st.read_only {
            return Err(match &st.load_error {
                Some(e) => format!("sshm.json could not be read ({e}), so it is not being changed"),
                None => "sshm.json was written by a newer shh, so it is not being changed".into(),
            });
        }
        f(&mut st.file);
        st.save();
        shh_remote::exec::set_share_connection(st.file.settings.share_connection_per_server);
        Ok(())
    }
}

pub fn find_server(slug: &str) -> Result<Server, String> {
    server::load()
        .into_iter()
        .find(|s| s.name == slug)
        .ok_or_else(|| format!("Server “{slug}” is missing from servers.conf"))
}

pub fn server_title(file: &MetaFile, s: &Server) -> String {
    file.servers
        .get(&s.name)
        .and_then(|m| m.display_name.clone())
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| s.name.clone())
}

fn server_json(s: &Server, file: &MetaFile) -> Value {
    let (r, g, b) = s.rgb();
    let meta = file.servers.get(&s.name);
    json!({
        "slug": s.name,
        "title": server_title(file, s),
        "host": s.host,
        "user": s.user,
        "port": s.port,
        "auth": s.auth,
        // the password itself never reaches the window
        "hasPassword": s.auth == "pass" && !s.secret.is_empty(),
        "keyPath": if s.auth == "key" { s.secret.as_str() } else { "" },
        "display": s.display(),
        "rgb": [r, g, b],
        "hue": PALETTE_NAMES[s.hue()],
        "icon": meta.and_then(|m| m.icon.clone()),
    })
}

/// The Windows build number, which the terminal needs: ConPTY rewraps lines
/// itself from build 21376 on, and the emulator must not do it a second time.
#[cfg(windows)]
fn windows_build() -> Option<u32> {
    #[repr(C)]
    struct OsVersionInfo {
        size: u32,
        major: u32,
        minor: u32,
        build: u32,
        platform: u32,
        service_pack: [u16; 128],
    }
    #[link(name = "ntdll")]
    extern "system" {
        fn RtlGetVersion(info: *mut OsVersionInfo) -> i32;
    }
    let mut v = OsVersionInfo {
        size: std::mem::size_of::<OsVersionInfo>() as u32,
        major: 0,
        minor: 0,
        build: 0,
        platform: 0,
        service_pack: [0; 128],
    };
    (unsafe { RtlGetVersion(&mut v) } == 0).then_some(v.build)
}
#[cfg(not(windows))]
fn windows_build() -> Option<u32> {
    None
}

#[tauri::command]
pub fn load(app: AppHandle, state: State<'_, AppState>) -> Value {
    let servers = server::load();
    let st = state.store.lock().unwrap();
    let marks: serde_json::Map<String, Value> = crate::marks::IDS
        .iter()
        .filter_map(|id| crate::marks::svg(id).map(|svg| (id.to_string(), json!(svg))))
        .collect();
    json!({
        "version": app.package_info().version.to_string(),
        "platform": std::env::consts::OS,
        "configDir": paths::config_dir().to_string_lossy(),
        "readOnly": st.read_only,
        "loadError": st.load_error,
        "ssh": tools::which("ssh"),
        "multiplex": shh_remote::exec::multiplex(),
        "windowsBuild": windows_build(),
        "servers": servers.iter().map(|s| server_json(s, &st.file)).collect::<Vec<_>>(),
        "projects": st.file.projects,
        "agents": st.file.agents,
        "settings": st.file.settings,
        "marks": marks,
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerInput {
    /// The slug being edited; None for a new server.
    original: Option<String>,
    title: String,
    host: String,
    user: String,
    port: String,
    auth: String,
    /// Empty while editing means "keep the saved one".
    password: String,
    key_path: String,
    icon: Option<IconRef>,
}

#[tauri::command]
pub fn save_server(state: State<'_, AppState>, input: ServerInput) -> Result<String, String> {
    let display = input.title.trim().to_string();
    let (host, user) = (input.host.trim().to_string(), input.user.trim().to_string());
    if display.is_empty() || host.is_empty() || user.is_empty() {
        return Err("Name, host and user are required".into());
    }
    let port = match input.port.trim() {
        "" => "22".to_string(),
        p => p.to_string(),
    };
    if port.parse::<u16>().is_err() {
        return Err("Port must be a number".into());
    }
    let existing = input
        .original
        .as_deref()
        .and_then(|o| server::load().into_iter().find(|s| s.name == o));
    let by_key = input.auth == "key";
    let secret = if by_key {
        input.key_path.trim().to_string()
    } else if !input.password.is_empty() {
        Server::encode_password(&input.password)
    } else {
        match &existing {
            Some(old) if old.auth == "pass" => old.secret.clone(),
            _ => String::new(),
        }
    };
    let bad = |s: &str| s.contains('|') || s.contains('\n') || s.contains('\r');
    if bad(&host) || bad(&user) || bad(&secret) {
        return Err("Fields can't contain | — it is the separator in servers.conf".into());
    }
    let old_slug = existing.as_ref().map(|s| s.name.clone());
    let new_slug = slug::unique(&display, &server::slugs(), old_slug.as_deref());
    // sshm.json first: if it can't be written, servers.conf is left alone too
    let (old, new, icon) = (old_slug.clone(), new_slug.clone(), input.icon);
    state.mutate(|f| {
        // carry the icon and the projects across a rename
        let mut m: ServerMeta = old.as_ref().and_then(|o| f.servers.remove(o)).unwrap_or_default();
        m.display_name = Some(display.clone());
        m.icon = icon;
        f.servers.insert(new.clone(), m);
        if let Some(o) = &old {
            if *o != new {
                for p in f.projects.iter_mut().filter(|p| p.server == *o) {
                    p.server = new.clone();
                }
            }
        }
    })?;
    server::update(
        Server {
            name: new_slug.clone(),
            host,
            user,
            port,
            auth: if by_key { "key".into() } else { "pass".into() },
            secret,
        },
        old_slug.as_deref().unwrap_or(&new_slug),
    );
    Ok(new_slug)
}

#[tauri::command]
pub fn delete_server(state: State<'_, AppState>, slug: String) -> Result<(), String> {
    state.mutate(|f| {
        f.servers.remove(&slug);
    })?;
    server::remove(&slug);
    Ok(())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectInput {
    id: Option<String>,
    name: String,
    server: String,
    path: String,
    agent: Option<String>,
    icon: Option<IconRef>,
}

#[tauri::command]
pub fn save_project(state: State<'_, AppState>, input: ProjectInput) -> Result<String, String> {
    let name = input.name.trim().to_string();
    let path = match input.path.trim() {
        "" => "~".to_string(),
        p => p.to_string(),
    };
    if name.is_empty() {
        return Err("Give the project a name".into());
    }
    if !shell::is_safe(&path) {
        return Err("The directory can't contain a newline".into());
    }
    if input.server.is_empty() {
        return Err("Pick a server".into());
    }
    let mut out = String::new();
    state.mutate(|f| match input.id.as_deref().and_then(|id| f.projects.iter_mut().find(|x| x.id == id)) {
        Some(x) => {
            x.name = name;
            x.path = path;
            x.server = input.server;
            x.agent = input.agent;
            x.icon = input.icon;
            out = x.id.clone();
        }
        None => {
            let mut np = Project::new(&name, &input.server, &path);
            np.agent = input.agent;
            np.icon = input.icon;
            np.order = f.projects.iter().map(|x| x.order).max().unwrap_or(-1) + 1;
            out = np.id.clone();
            f.projects.push(np);
        }
    })?;
    Ok(out)
}

#[tauri::command]
pub fn delete_project(state: State<'_, AppState>, id: String) -> Result<(), String> {
    state.mutate(|f| f.projects.retain(|p| p.id != id))
}

#[tauri::command]
pub fn save_agent(state: State<'_, AppState>, mut agent: AgentDef) -> Result<String, String> {
    agent.name = agent.name.trim().to_string();
    if agent.name.is_empty() {
        return Err("Give the agent a name".into());
    }
    if !shell::is_safe(&agent.command) || !shell::is_safe(&agent.shell) {
        return Err("The command can't contain a newline".into());
    }
    if agent.shell.trim().is_empty() {
        agent.shell = shh_core::meta::DEFAULT_SHELL.into();
    }
    let id = agent.id.clone();
    let mut out = id.clone();
    state.mutate(|f| match f.agents.iter_mut().find(|a| !id.is_empty() && a.id == id) {
        Some(a) => {
            agent.builtin = a.builtin;
            *a = agent;
        }
        None => {
            let taken = f.agents.iter().map(|a| a.id.clone()).collect();
            agent.id = slug::unique(&agent.name, &taken, None);
            agent.builtin = false;
            out = agent.id.clone();
            f.agents.push(agent);
        }
    })?;
    Ok(out)
}

#[tauri::command]
pub fn delete_agent(state: State<'_, AppState>, id: String) -> Result<(), String> {
    state.mutate(|f| {
        f.agents.retain(|a| a.id != id);
        for p in f.projects.iter_mut().filter(|p| p.agent.as_deref() == Some(id.as_str())) {
            p.agent = None;
        }
        if f.settings.default_agent == id {
            f.settings.default_agent = f.agents.first().map(|a| a.id.clone()).unwrap_or_default();
        }
    })
}

/// A partial update: only the keys given change, and settings this build does
/// not know about stay as they were.
#[tauri::command]
pub fn save_settings(state: State<'_, AppState>, patch: serde_json::Map<String, Value>) -> Result<(), String> {
    let mut failed = None;
    state.mutate(|f| {
        let Ok(Value::Object(mut current)) = serde_json::to_value(&f.settings) else { return };
        for (k, v) in patch {
            current.insert(k, v);
        }
        match serde_json::from_value(Value::Object(current)) {
            Ok(s) => f.settings = s,
            Err(e) => failed = Some(e.to_string()),
        }
    })?;
    match failed {
        Some(e) => Err(e),
        None => Ok(()),
    }
}

// MARK: - custom icons

fn icons_dir() -> std::path::PathBuf {
    paths::config_dir().join("icons")
}

/// A file name with no directory part, so an icon reference in sshm.json can
/// never point outside the icons folder.
fn plain_name(name: &str) -> bool {
    !name.is_empty() && !name.contains(['/', '\\', ':']) && name != "." && name != ".."
}

/// A custom icon as a data: URL the window can show.
#[tauri::command]
pub fn icon_data(name: String) -> Option<String> {
    if !plain_name(&name) {
        return None;
    }
    let bytes = std::fs::read(icons_dir().join(&name)).ok()?;
    let mime = match name.rsplit('.').next().map(|e| e.to_lowercase()).as_deref() {
        Some("jpg") | Some("jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("svg") => "image/svg+xml",
        _ => "image/png",
    };
    Some(format!("data:{mime};base64,{}", base64::engine::general_purpose::STANDARD.encode(bytes)))
}

/// Save a 256px PNG the window has already squared up, under the Mac app's
/// naming scheme: `<slug of the original name>-<6 hex>.png`.
#[tauri::command]
pub fn import_icon(stem: String, png: String) -> Result<IconRef, String> {
    let bytes = base64::engine::general_purpose::STANDARD.decode(png).map_err(|e| e.to_string())?;
    let dir = icons_dir();
    paths::create_private_dir(&dir).map_err(|e| e.to_string())?;
    let name = format!("{}-{}.png", slug::make(&stem), &shh_core::meta::new_id()[..6]);
    shh_core::fsutil::write_atomic(&dir.join(&name), &bytes, 0o600).map_err(|e| e.to_string())?;
    Ok(IconRef { kind: "image".into(), value: name })
}

/// Every custom icon on disk, newest first.
#[tauri::command]
pub fn custom_icons() -> Vec<String> {
    let Ok(rd) = std::fs::read_dir(icons_dir()) else { return Vec::new() };
    let mut files: Vec<(std::time::SystemTime, String)> = rd
        .filter_map(|e| e.ok())
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            let m = e.metadata().ok()?;
            (m.is_file() && !name.starts_with('.')).then(|| (m.modified().unwrap_or(std::time::UNIX_EPOCH), name))
        })
        .collect();
    files.sort_by(|a, b| b.0.cmp(&a.0));
    files.into_iter().map(|(_, n)| n).collect()
}

// MARK: - outside edits

/// servers.conf and sshm.json can change under us: the bash TUI, another shh,
/// a sync tool. Poll their timestamps and tell the window to reload.
pub fn watch_config(app: AppHandle) {
    let stamp = || {
        [server::file(), shh_core::meta::file()]
            .map(|p| std::fs::metadata(p).and_then(|m| m.modified()).ok())
    };
    std::thread::spawn(move || {
        let mut last = stamp();
        loop {
            std::thread::sleep(std::time::Duration::from_millis(1500));
            let now = stamp();
            if now == last {
                continue;
            }
            let state = app.state::<AppState>();
            {
                let mut st = state.store.lock().unwrap();
                *st = Store::load();
                shh_remote::exec::set_share_connection(st.file.settings.share_connection_per_server);
            }
            // loading may itself have written (a migration); don't loop on it
            last = stamp();
            let _ = app.emit("config-changed", ());
        }
    });
}
