# shh 1.4.0

Chat: work with Claude Code on your servers as a conversation, not only in a
terminal. Everything still runs over your normal SSH connection; nothing new
is installed on the server.

- **A Chat section.** Opening it turns the sidebar into your list of chats,
  with search and a server filter. Pick one to continue it, or start a new one.
- **Pick the project in the message box.** Choose a project (or any folder) and
  the server follows. Permissions and the model are chosen there too.
- **Replies stream in** as formatted text, with a card for each tool Claude
  uses. File edits show as diffs and to-do lists as checklists.
- **Claude can ask you.** Permission requests appear in the chat with Allow,
  Always in this chat, and Deny. Claude's own questions appear with choices to
  pick, and a plan waits for your approval before anything is changed.
- **Five permission modes:** Ask-free edits, Ask every time, Plan first,
  Read-only and Full trust.
- **Shell commands from the same box.** Start a line with `!` to run a command
  in the project folder; its output appears as a card you can stop or hand to
  Claude. The Terminal button opens a real terminal in that folder.
- **Long tasks survive a dropped connection.** With durable sessions on and
  tmux on the server, Claude keeps working if your Mac sleeps or the network
  drops, and the chat catches up when you are back.
- **Keep typing while Claude works.** A message sent mid-turn is queued and
  goes out when the turn ends. A notification tells you when Claude finishes or
  needs an answer while shh is in the background.
- Smoother motion across the app: pages slide, buttons respond to a press, and
  Reduce Motion is respected.

Chat needs Claude Code installed and signed in on the server. It is in the
macOS app only for now.
