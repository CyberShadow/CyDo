Stopping CyDo during startup now shuts it down gracefully

SIGTERM or Ctrl-C during startup used to kill the server outright and skip the graceful shutdown. The server now finishes starting, then stops its agents and exits cleanly. To end a stuck startup at once, send the signal three times.
