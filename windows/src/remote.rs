//! Everything done on a server outside a terminal tab: directory and file
//! listings, transfers, the tmux sessions left running, reachability.
//!
//! Transfers do not use `sftp -b`: batch mode rules out password logins unless
//! there is a shared connection to ride, and the OpenSSH that ships with
//! Windows cannot share one. A file goes through `cat`, a folder through
//! `tar`, each over one ordinary ssh — which works with either kind of login.
use crate::model::{self, AppState};
use crate::pty;
use serde::Serialize;
use serde_json::{json, Value};
use shh_core::server::{self, Server};
use shh_core::{shell, tools};
use shh_remote::exec::{self, RemoteError};
use shh_remote::files::{self, RemoteFiles};
use shh_remote::{clipboard, sessions};
use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use tauri::{AppHandle, Manager};
use tauri_plugin_clipboard_manager::ClipboardExt;
use tauri_plugin_dialog::DialogExt;
use tauri_plugin_notification::NotificationExt;
use tauri_plugin_opener::OpenerExt;

/// Run blocking work (every ssh round trip) off the window's thread.
async fn blocking<T, F>(f: F) -> Result<T, String>
where
    T: Send + 'static,
    F: FnOnce() -> Result<T, String> + Send + 'static,
{
    tauri::async_runtime::spawn_blocking(f).await.map_err(|e| e.to_string())?
}

fn text(e: RemoteError) -> String {
    e.to_string()
}

/// A local program that must not flash a console window.
fn quiet(program: &str) -> Command {
    #[allow(unused_mut)]
    let mut c = Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        c.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    c
}

fn ssh_args(server: &Server, script: &str) -> Vec<String> {
    let mut args = vec!["-p".to_string(), server.port.clone()];
    args.extend(exec::options(server, &exec::control_path(server), exec::share_connection()));
    args.push(server.target());
    // the remote login shell might be fish or anything else: sh explicitly
    args.push(format!("sh -c {}", shell::quote(script)));
    args
}

/// Run a script on the server with stdin and stdout wired to something other
/// than memory: a file, or another program's pipe.
fn ssh_stream(server: &Server, script: &str, stdin: Stdio, stdout: Stdio) -> Result<(), RemoteError> {
    let ssh = tools::ssh();
    let mut cmd = exec::command(&ssh, &ssh_args(server, script), server.password().as_deref());
    cmd.stdin(stdin).stdout(stdout).stderr(Stdio::piped());
    let mut child = cmd.spawn().map_err(|e| RemoteError::Spawn(format!("{ssh}: {e}")))?;
    let mut err = String::new();
    if let Some(mut e) = child.stderr.take() {
        let _ = e.read_to_string(&mut err);
    }
    let status = child.wait().map_err(|e| RemoteError::Spawn(e.to_string()))?;
    if status.success() {
        Ok(())
    } else {
        Err(RemoteError::Exited(status.code().unwrap_or(-1), err.trim().to_string()))
    }
}

fn file_name(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

/// Copy one local file or folder into a remote directory, keeping its name.
fn put(server: &Server, local: &Path, remote_dir: &str) -> Result<String, RemoteError> {
    let name = file_name(local);
    if name.is_empty() {
        return Err(RemoteError::Spawn(format!("{} has no name to copy under", local.display())));
    }
    let remote = files::join(remote_dir, &name);
    if local.is_dir() {
        let parent = local.parent().unwrap_or(Path::new("."));
        let mut tar = quiet("tar")
            .arg("-cf").arg("-").arg("-C").arg(parent).arg(&name)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| RemoteError::Spawn(format!("tar: {e}")))?;
        let pipe = tar.stdout.take().expect("piped");
        let sent = ssh_stream(
            server,
            &format!("tar -xf - -C {}", shell::quote(remote_dir)),
            Stdio::from(pipe),
            Stdio::null(),
        );
        let packed = tar.wait().map(|s| s.success()).unwrap_or(false);
        sent?;
        if !packed {
            return Err(RemoteError::Spawn(format!("Could not read {}", local.display())));
        }
    } else {
        let file = std::fs::File::open(local)
            .map_err(|e| RemoteError::Spawn(format!("{}: {e}", local.display())))?;
        ssh_stream(server, &format!("cat > {}", shell::quote(&remote)), Stdio::from(file), Stdio::null())?;
    }
    Ok(remote)
}

/// Copy one remote file or folder into a local folder, never over something
/// already there: a second `notes.txt` arrives as `notes 2.txt`.
fn get(server: &Server, remote: &str, is_dir: bool, local_dir: &Path) -> Result<PathBuf, RemoteError> {
    let name = remote.trim_end_matches('/').rsplit('/').next().unwrap_or("download").to_string();
    let dest = files::unique_local(&local_dir.join(&name));
    let io = |e: std::io::Error| RemoteError::Spawn(e.to_string());
    if !is_dir {
        let part = local_dir.join(format!(".{name}.{}.part", std::process::id()));
        let file = std::fs::File::create(&part).map_err(io)?;
        let got = ssh_stream(server, &format!("cat -- {}", shell::quote(remote)), Stdio::null(), Stdio::from(file));
        if let Err(e) = got {
            let _ = std::fs::remove_file(&part);
            return Err(e);
        }
        std::fs::rename(&part, &dest).map_err(io)?;
        return Ok(dest);
    }
    // unpack beside the destination, then move the folder into place
    let stage = local_dir.join(format!(".shh-download-{}", &shh_core::meta::new_id()[..8]));
    std::fs::create_dir_all(&stage).map_err(io)?;
    let result = (|| {
        let mut tar = quiet("tar")
            .arg("-xf").arg("-").arg("-C").arg(&stage)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| RemoteError::Spawn(format!("tar: {e}")))?;
        let pipe = tar.stdin.take().expect("piped");
        let fetched = ssh_stream(
            server,
            &format!("tar -cf - -C {} {}", shell::quote(&files::parent(remote)), shell::quote(&name)),
            Stdio::null(),
            Stdio::from(pipe),
        );
        let unpacked = tar.wait().map(|s| s.success()).unwrap_or(false);
        fetched?;
        if !unpacked {
            return Err(RemoteError::Spawn(format!("Could not unpack {name}")));
        }
        std::fs::rename(stage.join(&name), &dest).map_err(io)
    })();
    let _ = std::fs::remove_dir_all(&stage);
    result.map(|_| dest)
}

// MARK: - project form: browse for a directory

#[tauri::command]
pub async fn list_dirs(server: String, path: String) -> Result<Value, String> {
    blocking(move || {
        let s = model::find_server(&server)?;
        let l = shh_remote::fs::list(&s, &path).map_err(text)?;
        Ok(json!({ "path": l.path, "directories": l.directories }))
    })
    .await
}

// MARK: - sessions left running

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Background {
    server: String,
    name: String,
    slug: String,
    ordinal: i64,
    id4: String,
    created: i64,
    last_activity: i64,
    attached_clients: i64,
}

/// Every `shh-` tmux session on every server, and which servers could not be
/// asked. One thread per server, since each is a connection of its own.
#[tauri::command]
pub async fn background_sessions() -> Result<Value, String> {
    blocking(|| {
        let handles: Vec<_> = server::load()
            .into_iter()
            .map(|s| std::thread::spawn(move || (s.name.clone(), sessions::list(&s))))
            .collect();
        let (mut found, mut failed) = (Vec::new(), serde_json::Map::new());
        for h in handles {
            match h.join() {
                Ok((_, Ok(list))) => found.extend(list.into_iter().map(|b| Background {
                    server: b.server.name,
                    name: b.name,
                    slug: b.slug,
                    ordinal: b.ordinal,
                    id4: b.id4,
                    created: b.created,
                    last_activity: b.last_activity,
                    attached_clients: b.attached_clients,
                })),
                Ok((name, Err(e))) => {
                    failed.insert(name, json!(e.to_string()));
                }
                Err(_) => {}
            }
        }
        Ok(json!({ "sessions": found, "failed": failed }))
    })
    .await
}

#[tauri::command]
pub async fn kill_background(server: String, name: String) -> Result<(), String> {
    blocking(move || sessions::kill(&model::find_server(&server)?, &name, None).map_err(text)).await
}

// MARK: - files

#[tauri::command]
pub async fn files_list(server: String, path: String) -> Result<Value, String> {
    blocking(move || {
        let l = RemoteFiles::new(model::find_server(&server)?).list(&path).map_err(text)?;
        let entries: Vec<Value> = l
            .entries
            .iter()
            .map(|e| {
                json!({
                    "name": e.name, "isDir": e.is_dir, "isLink": e.is_link,
                    "size": e.size, "modified": e.modified, "mode": e.mode,
                })
            })
            .collect();
        Ok(json!({ "path": l.path, "entries": entries }))
    })
    .await
}

#[tauri::command]
pub async fn files_mkdir(server: String, path: String) -> Result<(), String> {
    blocking(move || RemoteFiles::new(model::find_server(&server)?).make_directory(&path).map_err(text)).await
}

#[tauri::command]
pub async fn files_rename(server: String, from: String, to: String) -> Result<(), String> {
    blocking(move || RemoteFiles::new(model::find_server(&server)?).rename(&from, &to).map_err(text)).await
}

#[tauri::command]
pub async fn files_delete(server: String, paths: Vec<String>) -> Result<(), String> {
    blocking(move || RemoteFiles::new(model::find_server(&server)?).delete(&paths).map_err(text)).await
}

/// Copy local files or folders into a remote directory. Returns how many went.
#[tauri::command]
pub async fn files_upload(server: String, directory: String, paths: Vec<String>) -> Result<usize, String> {
    blocking(move || {
        let s = model::find_server(&server)?;
        for p in &paths {
            put(&s, Path::new(p), &directory).map_err(text)?;
        }
        Ok(paths.len())
    })
    .await
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteItem {
    path: String,
    is_dir: bool,
}

/// Ask where to put them, then copy remote files or folders there. Returns the
/// folder chosen, or None when the picker was cancelled.
#[tauri::command]
pub async fn files_download(app: AppHandle, server: String, items: Vec<RemoteItem>) -> Result<Option<String>, String> {
    blocking(move || {
        let Some(folder) = app.dialog().file().set_title("Download to").blocking_pick_folder() else {
            return Ok(None);
        };
        let folder = folder.into_path().map_err(|e| e.to_string())?;
        let s = model::find_server(&server)?;
        for item in &items {
            get(&s, &item.path, item.is_dir, &folder).map_err(text)?;
        }
        Ok(Some(folder.to_string_lossy().into_owned()))
    })
    .await
}

// MARK: - paste and drop into a session

const CLIP_DIR: &str = "d=${XDG_CACHE_HOME:-$HOME/.cache}/sshm-clip";

/// Upload dropped files or folders for a session and return their remote
/// paths as they should be typed at a prompt. Each drop gets a directory of
/// its own, so names survive and two drops can't overwrite each other.
#[tauri::command]
pub async fn upload_to_session(app: AppHandle, id: String, paths: Vec<String>) -> Result<String, String> {
    blocking(move || {
        let s = pty::find(&app, &id).ok_or("That session is closed")?;
        let server = &s.spec.server;
        let script = format!("{CLIP_DIR}/drop-{}; mkdir -p \"$d\" && printf '%s' \"$d\"", clipboard::stamp());
        let dir = exec::run(&tools::ssh(), &ssh_args(server, &script), server.password().as_deref(), None)
            .map_err(text)?;
        let dir = dir.trim();
        if dir.is_empty() {
            return Err("The upload failed.".into());
        }
        let mut remote = Vec::new();
        for p in &paths {
            remote.push(put(server, Path::new(p), dir).map_err(text)?);
        }
        Ok(clipboard::typed(&remote))
    })
    .await
}

/// Upload a pasted image (PNG, base64) and return its remote path.
#[tauri::command]
pub async fn upload_image(app: AppHandle, id: String, png: String) -> Result<String, String> {
    use base64::Engine;
    blocking(move || {
        let s = pty::find(&app, &id).ok_or("That session is closed")?;
        let server = &s.spec.server;
        let bytes = base64::engine::general_purpose::STANDARD.decode(png).map_err(|e| e.to_string())?;
        let name = format!("clip-{}.png", clipboard::stamp());
        let out = exec::run(
            &tools::ssh(),
            &ssh_args(server, &clipboard::png_script(&name)),
            server.password().as_deref(),
            Some(&bytes),
        )
        .map_err(text)?;
        match out.trim() {
            "" => Err("The upload failed.".into()),
            path => Ok(clipboard::typed(&[path.to_string()])),
        }
    })
    .await
}

// MARK: - reachability, updates, the desktop

fn can_connect(host: &str, port: &str) -> bool {
    use std::net::ToSocketAddrs;
    let Ok(addrs) = format!("{host}:{port}").to_socket_addrs() else { return false };
    addrs
        .into_iter()
        .any(|a| std::net::TcpStream::connect_timeout(&a, std::time::Duration::from_secs(3)).is_ok())
}

/// Which servers answer on their ssh port right now.
#[tauri::command]
pub async fn reachability(app: AppHandle) -> Result<HashMap<String, bool>, String> {
    blocking(move || {
        let handles: Vec<_> = server::load()
            .into_iter()
            .map(|s| std::thread::spawn(move || (s.name.clone(), can_connect(&s.host, &s.port))))
            .collect();
        let map: HashMap<String, bool> = handles.into_iter().filter_map(|h| h.join().ok()).collect();
        *app.state::<AppState>().reach.lock().unwrap() = map.clone();
        Ok(map)
    })
    .await
}

fn newer(tag: &str, current: &str) -> bool {
    let parse = |s: &str| -> Vec<u64> {
        s.trim_start_matches('v').split('.').map(|p| p.parse().unwrap_or(0)).collect()
    };
    parse(tag) > parse(current)
}

/// The newest release on GitHub, through the curl that ships with Windows.
#[tauri::command]
pub async fn check_update(app: AppHandle) -> Result<Value, String> {
    blocking(move || {
        let url = format!("https://api.github.com/repos/{}/releases/latest", crate::REPO);
        let out = quiet("curl")
            .args(["-fsSL", "--max-time", "10", "-H", "Accept: application/vnd.github+json", &url])
            .stdin(Stdio::null())
            .output()
            .map_err(|e| format!("curl: {e}"))?;
        let v: Value = serde_json::from_slice(&out.stdout).map_err(|_| "Could not reach GitHub".to_string())?;
        let tag = v.get("tag_name").and_then(|t| t.as_str()).ok_or("No release found")?.to_string();
        let current = app.package_info().version.to_string();
        Ok(json!({
            "tag": tag,
            "newer": newer(&tag, &current),
            "url": format!("https://github.com/{}/releases/latest", crate::REPO),
        }))
    })
    .await
}

#[tauri::command]
pub fn open_url(app: AppHandle, url: String) -> Result<(), String> {
    // links come from terminal output: only ever hand the browser a web address
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return Err("Not a web address".into());
    }
    app.opener().open_url(url, None::<&str>).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn open_config_dir(app: AppHandle) -> Result<(), String> {
    shh_core::paths::ensure_dir();
    app.opener()
        .open_path(shh_core::paths::config_dir().to_string_lossy(), None::<&str>)
        .map_err(|e| e.to_string())
}

/// Pick a private key, starting in ~/.ssh.
#[tauri::command]
pub async fn pick_key_file(app: AppHandle) -> Result<Option<String>, String> {
    blocking(move || {
        let mut d = app.dialog().file().set_title("Private key");
        let ssh = shh_core::paths::ssh_dir();
        if ssh.is_dir() {
            d = d.set_directory(ssh);
        }
        match d.blocking_pick_file() {
            Some(f) => Ok(Some(f.into_path().map_err(|e| e.to_string())?.to_string_lossy().into_owned())),
            None => Ok(None),
        }
    })
    .await
}

/// Pick files to upload, or (with `folder`) one folder.
#[tauri::command]
pub async fn pick_files(app: AppHandle, folder: bool) -> Result<Vec<String>, String> {
    blocking(move || {
        let d = app.dialog().file().set_title("Upload");
        let picked = if folder {
            d.blocking_pick_folder().map(|f| vec![f])
        } else {
            d.blocking_pick_files()
        };
        Ok(picked
            .unwrap_or_default()
            .into_iter()
            .filter_map(|f| f.into_path().ok())
            .map(|p| p.to_string_lossy().into_owned())
            .collect())
    })
    .await
}

#[tauri::command]
pub fn notify(app: AppHandle, title: String, body: String) {
    let _ = app.notification().builder().title(title).body(body).show();
}

/// Text on the clipboard, for a right-click paste (which has no paste event
/// for the page to read).
#[tauri::command]
pub fn clipboard_text(app: AppHandle) -> String {
    app.clipboard().read_text().unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Transfers against a stand-in ssh that runs the "remote" command on this
    /// machine: a file through cat, a folder through tar, both directions.
    #[cfg(unix)]
    #[test]
    fn transfers_round_trip() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("shh-transfer-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let (bin, local, remote, back) = (root.join("bin"), root.join("local"), root.join("remote"), root.join("back"));
        for d in [&bin, &local, &remote, &back] {
            std::fs::create_dir_all(d).unwrap();
        }
        let ssh = bin.join("ssh");
        std::fs::write(&ssh, "#!/bin/sh\nfor last; do :; done\nexec sh -c \"$last\"\n").unwrap();
        std::fs::set_permissions(&ssh, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::env::set_var("PATH", format!("{}:{}", bin.display(), std::env::var("PATH").unwrap()));
        std::env::set_var("SHH_NO_MUX", "1");
        let server = Server {
            name: "s".into(), host: "h".into(), user: "u".into(), port: "22".into(),
            auth: "key".into(), secret: String::new(),
        };
        let remote_dir = remote.to_string_lossy().into_owned();

        // names that would break naive quoting
        let file = local.join("it's a file.txt");
        std::fs::write(&file, b"hello\n").unwrap();
        let folder = local.join("my folder");
        std::fs::create_dir_all(folder.join("inner")).unwrap();
        std::fs::write(folder.join("inner").join("deep.bin"), [0u8, 1, 2, 255]).unwrap();

        assert_eq!(put(&server, &file, &remote_dir).unwrap(), format!("{remote_dir}/it's a file.txt"));
        put(&server, &folder, &remote_dir).unwrap();
        assert_eq!(std::fs::read(remote.join("it's a file.txt")).unwrap(), b"hello\n");
        assert_eq!(std::fs::read(remote.join("my folder/inner/deep.bin")).unwrap(), [0u8, 1, 2, 255]);

        let got = get(&server, &format!("{remote_dir}/it's a file.txt"), false, &back).unwrap();
        assert_eq!(std::fs::read(&got).unwrap(), b"hello\n");
        // a second copy never overwrites the first
        let again = get(&server, &format!("{remote_dir}/it's a file.txt"), false, &back).unwrap();
        assert_eq!(again.file_name().unwrap().to_string_lossy(), "it's a file 2.txt");
        let dir = get(&server, &format!("{remote_dir}/my folder"), true, &back).unwrap();
        assert_eq!(std::fs::read(dir.join("inner/deep.bin")).unwrap(), [0u8, 1, 2, 255]);
        // nothing left behind
        let stray: Vec<_> = std::fs::read_dir(&back).unwrap().filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.starts_with('.')).collect();
        assert!(stray.is_empty(), "{stray:?}");
        // a missing file is an error, and leaves no partial download
        assert!(get(&server, &format!("{remote_dir}/nope"), false, &back).is_err());
        assert_eq!(std::fs::read_dir(&back).unwrap().count(), 3);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn versions() {
        assert!(newer("v1.6.1", "1.6.0"));
        assert!(newer("v1.10.0", "1.9.9"));
        assert!(!newer("v1.6.0", "1.6.0"));
        assert!(!newer("v1.5.9", "1.6.0"));
    }
}
