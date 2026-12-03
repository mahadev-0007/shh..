# shh 1.4.6

Chat no longer freezes or stalls in long sessions.

- **No more freezing while Claude works.** A long conversation was laid out
  again from top to bottom on every update, many times a second, which could
  lock up the whole app. Updates are now grouped, chats you aren't looking at
  wait until you open them, and only recent messages are kept on screen.
- **Opening and switching chats is fast.** Switching between open chats is
  instant, and a long chat opens with its latest messages; "Show earlier
  messages" at the top loads the rest.
- **Chat history takes far less space.** Screenshots and output from
  sub-agents' tools are no longer saved, and existing history is trimmed the
  first time a chat is opened (one 106 MB chat became 13 MB).
- **Auto permission mode.** Claude Code's auto mode is now in the permissions
  menu: it judges each action itself and runs what is safe without asking.
- **Full trust on a root login now explains itself.** Claude Code refuses
  that combination; the chat says so and suggests Auto, instead of repeating
  the raw error.
- **Shift+Return messages show properly.** A message typed with Shift+Return
  used to appear as an empty bubble.
