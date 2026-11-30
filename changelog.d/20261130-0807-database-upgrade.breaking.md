Back up the task database before upgrading if you may roll back

Before upgrading, back up `cydo.db` from the CyDo data directory, normally `~/.local/share/cydo/`. Installations still using the legacy path should back up `data/cydo.db` from the server's working directory. A version that predates the migrations cannot open the upgraded database. Restore the backup before starting an earlier version.

Commits: ef62bd43 70703c60 ba879234
