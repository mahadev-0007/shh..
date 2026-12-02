# shh 1.4.1

Attach files in chat, and send a queued message without waiting.

- **Attach files and pictures to a chat message.** Use the new Attach button,
  drop files onto the conversation, or paste a file or a screenshot into the
  message box. They are copied to the server when you send, and Claude opens
  them from there. Works when starting a new chat too.
- **Send now.** A message queued while Claude is busy has a Send now button:
  it stops what Claude is doing and sends your message straight away.
- **Fixed:** a long multi-line message could show as an empty bubble.

Attached files go to `~/.sshclaude/uploads` on the server. Folders and files
over 200 MB are not attached; copy those in Files.
