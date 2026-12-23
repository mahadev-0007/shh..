# shh 1.6.2

Windows servers that still opened with "'exec' is not recognized".

- **A wrong guess is no longer kept.** Earlier versions could decide a
  Windows server was Linux when the first check couldn't log in, and then
  remember that for good. shh now forgets those saved guesses and asks
  each server again.
- **It corrects itself.** If a session still opens with "'exec' is not
  recognized", shh takes that as the server saying it is Windows and
  starts the session again the right way, without you doing anything.
