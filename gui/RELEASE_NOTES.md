# shh 1.4.5

Slash commands in chat now show what they did.

- **`/clear` says so.** The conversation is marked as cleared at that point,
  and Claude starts fresh from there. Before, nothing appeared and it looked
  like the command had been ignored.
- **`/compact` reports the result,** with how many tokens the conversation
  took before and after.
- **Commands that answer with plain output** now show that output instead of
  an empty reply.
- **Commands that need Claude Code's own terminal screen,** such as `/rc`,
  now say so and point you to the Terminal button.
