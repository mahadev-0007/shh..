# shh 1.6.0

Windows servers work, and you can rename your chats.

- **Windows servers.** A server running Windows with OpenSSH now works
  like any other: projects open in their folder and run their agent, and
  nothing needs changing on the server.
- **Files on Windows.** The file browser and the folder picker list
  drives and folders, and you can upload, download, rename, delete and
  make folders. Pasting or dropping images and files into a session works
  too.
- **Chat on Windows.** Chats find Claude Code, and attachments, shell
  commands, the model list and importing sessions all work.
- **No keep-alive on Windows.** Windows has no tmux, so a session or chat
  there ends if the connection drops, and voice input is off.
- **Rename a chat.** Right-click a chat in the list and choose Rename…, or
  click the chat's title above the conversation. `/rename <name>` works too,
  and also renames Claude Code's own session.
