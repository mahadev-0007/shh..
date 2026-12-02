# shh 1.4.4

Sub-agents in chat are now shown properly.

- **An agents list above the message box.** Every agent and background
  command Claude starts is listed: who is working, who has finished, who
  failed or was stopped, what each is doing right now, and how many tools,
  tokens and minutes it has used. Click one to jump to it in the conversation.
- **Each sub-agent has its own card** in the conversation, with the task it
  was given, every step it took and the report it sent back.
- **Background agents are followed until they finish,** and the chat's status
  says how many agents and commands are still running instead of looking idle.
- **When a background agent reports back and Claude carries on by itself,**
  the chat shows it as working, with Stop available, like any other turn.
