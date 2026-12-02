# sshm.app

A coding-agent opener. You keep **servers**, you keep **projects** (a directory on
a server), and each project opens with an **agent** — Claude Code, Codex, Gemini
CLI, a plain shell — in one click, in a terminal embedded in the window.

* AppKit + [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm). No Electron,
  no Node, no Python. A 3.5 MB bundle, one process, ~65 MB resident.
* Shares `~/.config/sshm/servers.conf` with the bash TUI, byte for byte, in both
  directions and live.

## Build

```sh
./build.sh          # -> sshm.app
open sshm.app       # or drag into /Applications
```

Needs the Swift toolchain (Xcode or Command Line Tools). The first build fetches
SwiftTerm; after that it is offline.

## The shape of it

A slim icon rail down the left — **Dashboard · Projects · Servers · Settings** —
and a rounded pill bar at the top of each page. Live sessions appear as pills in
that same bar, after a divider, each with a status dot: green while the process
is alive, grey once it exits.

* **Dashboard** — reachability and count tiles, what's running now, quick-launch
  cards, and what you opened recently.
* **Projects** — a card per project. Click to open; ⌥-click to force a second
  session when one is already running. Filter by server from the pill bar.
* **Servers** — a card per machine, with a Shell button and a full-page editor.
* **Settings** — Agents, Appearance, Config.

Every server, project and agent takes an icon you choose. One picker, four tabs:
**Emoji**, **Symbols** (SF Symbols, filtered to what this OS actually has),
**Logos** (vector marks drawn in code — Claude, OpenAI, Gemini, Cursor, terminal,
tmux, braces), and **Custom** — your own image. Custom takes png, jpeg, heic,
tiff, gif, pdf or icns; the file is copied into `~/.config/sshm/icons/`,
normalised to a 256px PNG, and referenced by name. You can also **drag an image
file straight onto any icon chip** in an edit form. Right-click a custom icon in
the picker to delete it.

The bundled logos are simplified marks, not official artwork — for an exact logo,
drop the real file in through the Custom tab. Colour is derived from the server's name with the same hash the
bash TUI uses, so a machine keeps its identity in both front ends — a pastel on
the cards, the vivid hue as the terminal's wash.

## Naming

You type a real name ("SaaS Server"); a slug (`saas-server`) is derived from it
and used as the key in `servers.conf`, so `sshm saas-server` still works in the
terminal. The slug is shown on the edit page and can be overridden.

## How a project opens

```
ssh -t user@host 'exec ${SHELL:-/bin/sh} -lc "cd -- <path> || exit 1; <agent>; exec $SHELL -l"'
```

Three things in there matter:

* **`-t`** forces a pty. Without one, full-screen agents like `claude` and
  `codex` refuse to start or render garbage.
* **A login shell** (`-lc`) sources `~/.zprofile`, where nvm/asdf/npm put these
  CLIs on the `PATH`. Without it you get "command not found" for a tool that
  works fine when you ssh in by hand. If yours is set up in `~/.zshrc` instead,
  change that agent's shell to `${SHELL:-/bin/sh} -lic` in Settings → Agents.
* **`exec $SHELL -l` at the end** (per-agent "Keep shell") leaves you at a prompt
  in the project directory when the agent exits, instead of the tab dying.

Paths and commands are single-quoted recursively, so spaces, apostrophes and `~`
all survive. The project editor shows the exact command it will run.

Opening several projects on one server reuses a single authenticated connection
(`ControlMaster` on a per-server socket), so you're asked for the password once.
Turn it off in Settings → Appearance.

## Chat mode

The **Chat** section runs Claude Code on a server as a conversation instead of a
terminal. Opening it turns the sidebar into the list of chats (search, filter by
server, "Menu" to go back); the right side is the selected chat, or the new-chat
screen. The message box carries the choices: server, project folder (projects,
recent folders, browse, or a typed path) and permissions. Sending the first
message creates the chat. Filtering the list to one server also shows Claude
sessions started there outside the app, ready to resume.

* Claude Code runs headless (`claude -p --input-format stream-json
  --output-format stream-json`) on an ssh exec channel with no pty. Its JSON
  events become the message list: streamed Markdown, tool cards, results.
* A line starting with `!` is a shell command. It runs in the project folder on
  its own channel and streams into a card, with Stop and "Send to Claude". Each
  one is a fresh shell, so `cd` and `export` don't carry over.
* **Terminal** opens a normal terminal tab on the same server in that folder.
* The permission menu sets what Claude may do unasked: Ask-free edits, Ask
  every time, Plan first, Read-only, Full trust. It applies when Claude Code
  starts, so changing it restarts the process and resumes the session. The
  model menu beside it works the same way.
* Claude Code runs with `--permission-prompt-tool stdio`, so whatever the mode
  doesn't cover comes to the chat as a card: Allow / Always in this chat / Deny
  for a tool, choices to pick for Claude's own questions (AskUserQuestion), and
  Approve / Keep planning for a plan. "Always" is kept for the session only;
  nothing is written on the server. Read-only refuses instead of asking.
* A message typed while Claude is busy is queued and sent when the turn ends.
  To-do lists show as checklists and file edits as diffs. When the app is in
  the background, a notification says when Claude finishes or needs an answer.
* With "durable sessions" on and tmux on the server, Claude Code runs inside
  tmux and talks through files in `~/.sshclaude/<chat>/`. A dropped connection,
  or quitting the app, does not stop the turn; reconnecting reads from the last
  line seen. "Clean up" on the server page removes finished chats.
* Everything rides the server's existing control socket: one ssh connection
  for the chat, its commands and any terminal tabs. Nothing is installed on the
  server.

Chats are kept in `~/.config/sshm/chats.json`, and every raw line exchanged with
Claude Code in `~/.config/sshm/chats/<id>.log` (the Debug button shows it live).

The parser, transcript model and engine are the `ChatCore` target, which has no
AppKit in it. `swift test` runs its tests; `swift run chatprobe --dir <folder>
"a message"` drives the engine from a terminal. A debug build also honours
`SSHM_CHAT_LOCAL=1`, which runs chat channels in a local shell instead of ssh.

## Agents

Seeded: Claude Code, Claude Code (continue), **Command Code** (`cmd`), Codex,
Gemini CLI, Aider, opencode, Cursor Agent, Shell, tmux, Editor. Each is just a name, an icon, a command, the
shell wrapper, and whether to keep a prompt afterwards — edit them or add your
own in Settings. An empty command means "just cd there".

## Keys

| Key | Action |
| --- | --- |
| `⌘1`–`⌘4` | Dashboard / Projects / Servers / Settings |
| `⌘N` | new project (or server, on the Servers page) |
| `⇧⌘N` | new server |
| `⌘W` | close the current session |
| `⇧⌘[` / `⇧⌘]` | previous / next session |
| `⌘R` | re-read both config files |
| `⌃⌘F` | focus mode — hide the sidebar and top bar, terminal owns the window |
| `⌃⇧⌘F` | macOS full screen |
| `⌘,` | Settings |

## Versioning and updates

The app carries a version (`gui/VERSION` → `CFBundleShortVersionString`) and a
build number (the commit count → `CFBundleVersion`), and updates itself through
[Sparkle](https://sparkle-project.org). Settings → Updates shows the version, a
"check now" button and an automatic-check toggle; ⌘-menu → Check for Updates…
does the same.

Because the app has no Developer ID, updates are authenticated by an EdDSA
signature on each archive rather than by code signing. Releases live on GitHub
Releases with an `appcast.xml` feed in the repo. See
[RELEASING.md](RELEASING.md) — including the one-time Gatekeeper step each
teammate needs on first install.

If ssh sessions are live when an update is ready, the app says so and asks
before relaunching instead of dropping them.

## Storage

| File | Holds |
| --- | --- |
| `~/.config/sshm/servers.conf` | host, user, port, auth, secret — the format the bash TUI defines. Untouched. |
| `~/.config/sshm/sshm.json` | display names, icons, projects, agents, settings. Nothing secret. |
| `~/.config/sshm/sharing.json` | remote sessions: on/off, open invites (token hashes only), guests. |
| `~/.config/sshm/keys/` | the keys this Mac made to join other people's Macs. |

Both are mode `0600`, written atomically, and watched — an edit from the bash TUI
shows up here within a second, and vice versa. Passwords remain base64 in
`servers.conf`, which is obfuscation and not encryption; the app says so in
Settings → Config. They still reach `sshpass` on **file descriptor 3** through a
fifo in a `0700` directory, so they never appear in `argv` or on disk.

If a server disappears from `servers.conf`, projects pointing at it are **not**
deleted — they show dimmed as orphans, with an explicit cleanup action in
Settings → Config.

## Environment

| Variable | Default | Meaning |
| --- | --- | --- |
| `SSHM_ALIVE_INTERVAL` | `20` | keepalive seconds |
| `SSHM_ALIVE_COUNT` | `3` | missed keepalives before teardown |
| `SSHM_CONNECT_TIMEOUT` | `10` | ssh connect timeout |
| `SSHM_TERM` | `xterm-256color` | `TERM` sent to the remote host |
| `XDG_CONFIG_HOME` | `~/.config` | where `sshm/` lives |
| `SSHM_SHARE_PORT` | `7022` | port the invite listener uses on the tailnet address |
| `SSHM_SSH_DIR` | `~/.ssh` | where `authorized_keys` / `known_hosts` are edited (for testing) |
| `SSHM_SHARE_TEST_BIND` | — | bind the invite listener here and skip Tailscale; testing only |

## Sessions that survive a bad connection

Each project's agent runs inside `tmux` on the server, in a session named after
the project. When the link drops the agent keeps working; reconnecting attaches
to the same one, mid-conversation, with scrollback intact. shh retries on its
own with backoff, pausing while the Mac is offline, and never retries a session
you exited yourself or one refused for a bad password.

Needs `tmux` on the server. Without it, sessions run directly as before — shh
probes for it on first connect and falls back quietly. Turn the whole thing off
in Settings → Sessions.

A project can have as many sessions as you like: right-click a tab → **Duplicate
Session**, or ⇧⌘D. Each duplicate is a genuinely independent agent with its own
tmux session, and tabs after the first are labelled `#2`, `#3`.

## Notifications

shh raises a macOS notification when a session wants you, but only for a session
you are **not** currently watching — no banner for the terminal already in front
of you, just an amber dot on its tab.

| Trigger | Notes |
| --- | --- |
| Terminal bell | What Claude Code and most agents ring when they finish or need input. Survives tmux. |
| OSC 9 / OSC 777 | Notifications a tool sends itself. **tmux filters these**, so they rarely arrive with Keep alive on. |
| Connection | Dropped, reconnected, or exited with an error. |
| Went quiet | Guesses a long run finished when output stops for 15s. Off by default; it misfires. |

Claude Code only rings the bell when `preferredNotifChannel` is set to
`terminal_bell` in its settings — without that, use the connection and
went-quiet triggers instead.

macOS asks permission the first time a notification fires; if refused, shh
bounces its Dock icon instead.

## Images into a session

Paste (`⌘V`) or drag an image into a running session and it is uploaded to the
server over that session's existing connection; the remote path is then typed
into the terminal, ready to hand to the agent.

**Your clipboard is never written to.** The bash TUI's watcher polls the
pasteboard and replaces it with the remote path the moment any image appears,
which silently breaks local copy/paste. Here the upload happens only when you
paste or drop into a session, and the path goes straight into the terminal —
which is where you wanted it anyway.

Files land in `~/.cache/sshm-clip/` on the server. Turn the whole thing off in
Settings → Appearance → Paste images, and `⌘V` goes back to a plain text paste.

## Remote sessions over Tailscale

Let one specific person ssh into your Mac, without exchanging passwords or keys
by hand.

**On the Mac being shared** — Settings → Sharing → *Allow remote sessions*, then
**New invite**. You get a link to send them directly:

```
shh://join?a=100.101.102.103&h=bobs-mbp.tail1234.ts.net&u=bob&fp=…&t=…
```

**On theirs** — Servers → *Join with invite* (⇧⌘J), or just click the link. When
they do, you're asked to approve them by their Tailscale account and device.
Allow it and they land in a shell on your Mac; the server is saved for next time.

How it works:

* The invite carries a one-time token (stored here only as a hash), expires in 15
  minutes, and is burned the moment anyone presents it — two people racing the
  same link can't both reach the prompt. A second use is refused and you're told.
* Their shh makes a fresh ed25519 key and POSTs the token and public key to a
  small listener bound **only to this Mac's Tailscale address** (port 7022).
  `tailscale whois` names the caller; that's what the approval prompt shows.
* Approved, the key is appended to `~/.ssh/authorized_keys` as
  `from="<their tailnet IPs>",no-port-forwarding,no-agent-forwarding,no-X11-forwarding … shh-guest:<id>`.
  The key works only from their device, and only lines with that tag are ever
  touched.
* The invite also carries this Mac's host key fingerprint, so their shh writes
  `known_hosts` itself and refuses an impostor rather than asking them to trust
  one.
* **Revoke** deletes their line and ends any session they have open. Turning the
  switch off does that for everyone.

Requirements: Tailscale on both Macs, with yours reachable from theirs — the same
tailnet, or share the machine with them from the Tailscale admin console. And
macOS **Remote Login** on (System Settings → General → Sharing); shh checks and
links you there. Tailscale SSH isn't used because the Mac App Store and standalone
Tailscale apps can't run its server; plain sshd works with all of them.

Access lasts while the switch is on, even if shh is closed — it's an ordinary
`authorized_keys` entry.

## Not done yet

Drag-to-reorder project cards, `ssh-copy-id` from the server editor, the
host-key trust prompt on `exit 6`, and the recent-activity filter pills.
