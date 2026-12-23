# shh 1.6.3

Chats on Windows servers that sat on "Working…" without answering.

- **Chats start on stricter Windows machines.** The helper that keeps a
  chat alive no longer runs from a script file, which some Windows
  machines refuse by policy.
- **A chat that can't start says so.** If that helper stops without
  finishing, the chat now ends with an error within a few seconds instead
  of waiting for ever.
