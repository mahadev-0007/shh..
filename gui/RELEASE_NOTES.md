# shh 1.4.2

A chat no longer loses what Claude wrote while the connection was down.

- **Reopening shh while the server is out of reach.** The chat now shows as
  disconnected, keeps trying, and collects everything Claude wrote in the
  meantime once the server is back. Before, it looked as if the reply had
  never happened.
- **If Claude Code stopped on the server while you were away,** what it had
  already written is still fetched and shown.
- **A message sent right after a drop is no longer swallowed.** It waits
  behind the turn that is still running on the server and goes out when that
  turn ends.
- Coming back to shh retries a lost connection straight away, and the
  Reconnect button starts a fresh round of tries.
