# shh 1.6.6

The Ubuntu app's file browser and folder picker work on Windows servers.

- **Ubuntu: browsing a Windows server.** Choosing a project folder on a
  Windows server failed with "…operable program or batch file". The
  folder picker and the file browser now list Windows folders, starting
  in your home folder, with the drives one level above `C:`. New folder,
  rename, delete, upload and download work there too.
- **Ubuntu: Windows servers are recognised sooner.** Opening the folder
  picker asks the server what it is, so a project made that way connects
  correctly the first time.
- Dropping or pasting a file into a session on a Windows server is not
  yet supported in the Ubuntu app.
