# shh 1.4.3

Sub-agents in chat are now shown properly.

- **Each sub-agent has its own card.** It shows what the agent was asked,
  what it is doing right now, how many tools it has used and for how long.
  Open the card for the full task, every step, and the agent's report.
- **Background agents are followed until they finish.** Their card keeps
  spinning after the reply ends, and the chat's status reads "1 agent in the
  background" instead of looking idle.
- **When a background agent reports back and Claude carries on by itself,**
  the chat shows it as working, with Stop available, like any other turn.
