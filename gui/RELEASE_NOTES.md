# shh 1.6.1

Agents keep running: on Windows servers, and when you send or change
permissions mid-task.

- **Chats on Windows survive the app closing.** A chat on a Windows server
  now keeps working when shh quits, crashes or loses the connection, the
  way chats on Linux and Mac servers already did. Reopen the chat and it
  picks up where the work is. Chats started before this update still end
  with the app; new ones don't.
- **Send now no longer stops anything.** A queued message sent with Send
  now goes straight to Claude, which reads it at its next step. Subagents
  and background tasks carry on.
- **Changing permissions doesn't restart Claude.** Re-run with more
  permissions, or switching to Full trust while Claude is working, used to
  restart Claude Code and end its agents. Now it stays up and shh approves
  its requests for you. Claude's own questions and plans still come to you.
- **Stop is more patient.** Once Claude confirms it is stopping, shh gives
  it a minute to wind down before ending it, so background tasks survive.
- **First connection to a Windows server.** A new Windows server could
  open with "'exec' is not recognized" because shh mistook it for Linux
  when the first check couldn't log in. It now connects first, lets you
  accept the host key or type the password, and then starts the session.
