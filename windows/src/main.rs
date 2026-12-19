//! shh for Windows: the Mac and Ubuntu apps' twin. Same config files, same
//! remote commands. The window is the system WebView2, the terminal is
//! xterm.js on a ConPTY, and ssh is the OpenSSH client that ships with Windows.
#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

mod model;
mod pty;
mod remote;

// The agent marks are drawn by the Ubuntu app's code, shared as a source file
// because the crate around it needs GTK. Its own tests need GTK too, so a test
// build of this crate gets an empty stand-in.
#[cfg(not(test))]
#[allow(dead_code)]
#[path = "../../linux/crates/shh-icons/src/marks.rs"]
mod marks;
#[cfg(test)]
mod marks {
    pub const IDS: [&str; 0] = [];
    pub fn svg(_: &str) -> Option<String> {
        None
    }
}

use tauri::Manager;

pub const REPO: &str = "mahadev-0007/shh..";

/// ssh runs this same program when it wants a password for a background
/// helper (a file listing, an upload): the prompt is the argument and the
/// answer goes to stdout. Anything that is not a password prompt — a host key
/// question, a key passphrase — is refused, so ssh fails instead of being told
/// something it did not ask for.
fn answer_askpass(secret: &str) -> ! {
    use std::io::Write;
    let prompt = std::env::args().nth(1).unwrap_or_default().to_lowercase();
    if prompt.contains("password") && !prompt.contains("passphrase") {
        let mut out = std::io::stdout();
        let _ = writeln!(out, "{secret}");
        let _ = out.flush();
        std::process::exit(0);
    }
    std::process::exit(1);
}

/// Debug builds only: run `SHH_DEV_SCRIPT` in the window once it has loaded,
/// so the interface can be driven from a shell while developing.
#[cfg(debug_assertions)]
fn dev_script(app: &tauri::AppHandle) {
    let Ok(script) = std::env::var("SHH_DEV_SCRIPT") else { return };
    let app = app.clone();
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_secs(2));
        if let Some(w) = app.get_webview_window("main") {
            let _ = w.eval(&script);
        }
    });
}
#[cfg(not(debug_assertions))]
fn dev_script(_: &tauri::AppHandle) {}

/// Lets a dev script report back to the shell that started the app. Prints
/// only in debug builds.
#[tauri::command]
fn dev_log(text: String) {
    if cfg!(debug_assertions) {
        eprintln!("[dev] {text}");
    }
}

fn main() {
    if let Ok(secret) = std::env::var("SHH_ASKPASS_SECRET") {
        answer_askpass(&secret);
    }
    if let Ok(exe) = std::env::current_exe() {
        shh_remote::exec::set_askpass(&exe.to_string_lossy());
    }

    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            if let Some(w) = app.get_webview_window("main") {
                let _ = w.unminimize();
                let _ = w.show();
                let _ = w.set_focus();
            }
        }))
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_clipboard_manager::init())
        .manage(model::AppState::new())
        .setup(|app| {
            model::watch_config(app.handle().clone());
            dev_script(app.handle());
            Ok(())
        })
        .on_window_event(|window, event| {
            // closing the window ends every ssh; durable sessions live on in
            // tmux on their servers
            if let tauri::WindowEvent::Destroyed = event {
                pty::terminate_all(window.app_handle());
            }
        })
        .invoke_handler(tauri::generate_handler![
            model::load,
            model::save_server,
            model::delete_server,
            model::save_project,
            model::delete_project,
            model::save_agent,
            model::delete_agent,
            model::save_settings,
            model::icon_data,
            model::import_icon,
            model::custom_icons,
            pty::open_session,
            pty::start_session,
            pty::write_session,
            pty::resize_session,
            pty::close_session,
            remote::list_dirs,
            remote::background_sessions,
            remote::kill_background,
            remote::files_list,
            remote::files_mkdir,
            remote::files_rename,
            remote::files_delete,
            remote::files_upload,
            remote::files_download,
            remote::upload_to_session,
            remote::upload_image,
            remote::reachability,
            remote::check_update,
            remote::open_url,
            remote::open_config_dir,
            remote::pick_key_file,
            remote::pick_files,
            remote::notify,
            remote::clipboard_text,
            dev_log,
        ])
        .run(tauri::generate_context!())
        .expect("shh could not start");
}
