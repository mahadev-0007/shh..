# shh 1.4.7

Fixes for the chat message box, permissions and models.

- **Pasted messages show properly.** A long paste could appear in the chat
  as an empty dark bubble. Long messages are now drawn in pieces.
- **The message box scrolls.** Long text, typed or pasted, can be scrolled
  instead of being cut off.
- **Paste files and screenshots.** Cmd-V with a copied file or a screenshot
  on the clipboard attaches it, like dropping it on the box.
- **New chats start in Auto.** Full trust is no longer carried over to a new
  chat; choose it again when you want it.
- **Permission changes apply at once,** even while Claude is working. They
  used to wait for a restart that didn't always happen.
- **Models come from Claude Code.** The model menu lists what Claude Code on
  the server offers, Fable included, and switching takes effect at once.
