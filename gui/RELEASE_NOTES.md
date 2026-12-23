# shh 1.6.4

Dropping or pasting files into a session works on servers that won't
share a connection.

- **Uploads log in by themselves.** A dropped or pasted file could fail
  with "Permission denied" or "Connection closed" beside a session that
  was working. The transfer now uses scp, which signs in with the server's
  saved password or key when it can't share the session's connection.
- **Servers without a file-transfer service.** If the first attempt
  fails on a Windows server, shh tries again with the older copy method.
