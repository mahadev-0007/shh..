# shh 1.6.5

Follow-up messages reach Claude while it is still working, and the Ubuntu
app can open projects on Windows servers.

- **Messages sent mid-turn.** A message you send while Claude is working
  is handed to it straight away, so it folds it into the answer it is
  already writing instead of finishing without it and starting over.
  Slash commands still wait for the turn to end.
- **Ubuntu: Windows servers.** Opening a project on a Windows server
  failed with "'exec' is not recognized". The Ubuntu app now sends
  PowerShell to a Windows server. The first connection to one fails once,
  says "This is a Windows server", and starts again by itself; after
  that it connects correctly. The file browser and uploads are not yet
  adapted for Windows servers on Ubuntu.
- **Ubuntu: the right version number.** The app showed "1.3.1" and kept
  offering an update whatever was installed. It now shows the release
  it came from.
