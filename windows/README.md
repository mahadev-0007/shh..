# shh for Windows

The Windows port of shh: one `shh.exe`, written in Rust. The window is the
WebView2 that ships with Windows 10 and 11, the terminal is xterm.js on a
ConPTY, and ssh is the OpenSSH client Windows already has. No Electron, and no
Node or Python at build or run time.

It reads and writes the same files as the Mac app, the Ubuntu app and the
`sshm` terminal version, and sends the same remote commands, so a project
opened here lands in the same tmux session it has on the others.

Targets Windows 10 (1809 and later) and Windows 11, x64.

## Install

Download `shh_<version>_x64-setup.exe` from the
[latest release](https://github.com/mahadev-0007/shh../releases/latest) and run
it. It installs for the current user, with no administrator prompt.
`shh_<version>_x64-portable.exe` is the same program without an installer.

It needs the **OpenSSH Client**, which is installed by default on current
Windows. If shh says it is missing: Settings → System → Optional features →
Add a feature → OpenSSH Client.

## What is here

* Servers, projects and agents, with the server colours, icons and agent marks.
* Sessions in tabs. Projects open inside tmux on the server, so the agent keeps
  running when a tab closes or the link drops; shh reconnects with a growing
  pause and picks the session back up.
* Saved passwords are typed for you at ssh's prompt. Key logins use the key
  file you pick, or your ssh agent and default keys when the field is blank.
* Sessions page: what is open, and what is still running on each server, with
  Attach and End.
* Files: browse a server, upload files and folders, download, rename, delete.
* Paste an image, or drop files on a session: they are uploaded and their
  remote paths typed at the prompt.
* Notifications for the bell, for OSC 9 / OSC 777, for a dropped link, and
  optionally for a long run going quiet.
* A command palette on `Ctrl+Shift+P`.

Not here yet: Sharing (Tailscale invites), voice input, and the Mac app's Chat.

## Build

```powershell
# Rust from https://rustup.rs, with the MSVC build tools it asks for
cd windows
cargo test             # includes pty tests that run on a real ConPTY
cargo build --release  # -> target\release\shh.exe, complete and runnable
```

The installer comes from Tauri's bundler:

```powershell
cargo install tauri-cli --version "^2" --locked
cargo tauri build      # -> target\release\bundle\nsis\shh_<version>_x64-setup.exe
```

CI (`.github/workflows/windows.yml`) builds the installer on every `v*` tag
and attaches it, with the portable exe, to the GitHub release that
`gui/release.sh` creates. It cross-builds on a Linux runner with `cargo-xwin`:
GitHub's Windows runners cannot check out a repository whose name ends in
dots, so CI cannot run anything on Windows.

Instead, each run also offers a `shh-windows-tests` download: the three test
programs and `shh-debug.exe`, a debug build that takes `SHH_DEV_SCRIPT` (below).
Copy them to a Windows machine and run them there; the pty tests in
`src/pty.rs` then run on a real ConPTY. 1.6.0 was checked this way on Windows
11 (build 26100): all tests, the password helper, a session through `ssh.exe`,
and the installer's install and uninstall. Not yet exercised there: a
logged-in session, tmux projects, and file transfers.

### Working on it from a Mac or Linux machine

Everything except ConPTY itself is portable, so the app builds and runs
natively for development:

```sh
cd windows
cargo run
SHH_NO_MUX=1 cargo run     # behave as on Windows: no shared ssh connections
cargo check --target x86_64-pc-windows-msvc   # needs llvm-rc on PATH for the icon
```

In a debug build, `SHH_DEV_SCRIPT='<javascript>'` runs a script in the window
two seconds after launch, and the `dev_log` command prints to the terminal that
started the app. That is how the interface is driven without a mouse.

## Layout

| Path | Holds |
| --- | --- |
| `src/main.rs` | start-up, the askpass mode, command registration |
| `src/model.rs` | servers.conf and sshm.json: load, edit, watch for outside changes |
| `src/pty.rs` | one ssh on a pseudo-terminal: launch, password prompt, exit |
| `src/remote.rs` | listings, transfers, tmux sessions, reachability, updates |
| `ui/` | the window: plain HTML, CSS and JavaScript, no build step |
| `ui/vendor/` | xterm.js 5.5 and two of its addons (MIT), as published |

The file formats, the name→hue hash, shell quoting and every remote command
come from `../linux/crates/shh-core` and `shh-remote`, shared with the Ubuntu
app. `shh-remote` is used without its GTK feature.

## Differences from the Mac and Ubuntu apps

* **One connection per helper.** Windows' OpenSSH cannot share a connection
  between processes (no ControlMaster), so a file listing or an upload logs in
  by itself instead of riding the open session. It costs a second or two per
  operation and is otherwise invisible.
* **Passwords.** There is no `sshpass` on Windows. In a session, shh watches
  for ssh's own password prompt and types the saved password once; a host key
  question still appears in the terminal for you to answer. For background
  operations, ssh asks `shh.exe` itself for the password (`SSH_ASKPASS`), which
  only ever answers a password prompt. If a server's host key is not trusted
  yet, a background operation fails until you have opened a session to it once
  and accepted the key.
* **Transfers.** A file goes through `cat` and a folder through `tar`, over an
  ordinary ssh, rather than `sftp -b`: batch mode rules out password logins
  when there is no shared connection. The server needs `tar` for folders;
  Windows has shipped its own since 1803.
* **Shortcuts.** `Ctrl` belongs to the shell inside a terminal, so window
  shortcuts use `Ctrl+Shift` or `Alt`, as Windows Terminal does:
  `Ctrl+Shift+P` palette, `Ctrl+Shift+W` close tab, `Ctrl+Tab` next tab,
  `Alt+1`…`9` go to tab, `Ctrl` `+`/`-` text size. `Ctrl+C` copies when text
  is selected and is the interrupt key otherwise; `Ctrl+V` and right-click
  paste.
* **Updates.** The app checks GitHub for a newer release and points you at the
  download; it does not replace itself.
* **Icons.** SF Symbols do not exist here, so a symbol name saved by the Mac
  app shows as the item's initial.
* **Remote notifications.** OSC 9 and OSC 777 pass through ConPTY on current
  Windows 11. Older consoles drop escape sequences they do not know, and tmux
  filters them anyway. The bell always works.

## Storage

The same files as the other apps — `servers.conf`, `sshm.json`, `icons/` —
written atomically and watched for outside edits. The folder is:

1. `%XDG_CONFIG_HOME%\sshm` if that variable is set;
2. `%USERPROFILE%\.config\sshm` if it already exists, which is where `sshm`
   under Git Bash keeps it, so the two share one config;
3. otherwise `%APPDATA%\sshm`.

Files there take the folder's permissions, which on a normal profile means
your account only.
