# shh 1.6.3

Fixes for Windows servers: chats that never answered, and drops that
failed with "Permission denied".

- **Dropping or pasting a file into a session.** The upload could fail
  with "Permission denied" beside a session that was working, because it
  had no way to log in when it couldn't share the session's connection.
  It now opens its own connection with the server's saved key or password.
- **Chats start on stricter Windows machines.** The helper that keeps a
  chat alive no longer runs from a script file, which some Windows
  machines refuse by policy.
- **A chat that can't start says so.** If that helper stops without
  finishing, the chat now ends with an error within a few seconds instead
  of sitting on "Working…".
