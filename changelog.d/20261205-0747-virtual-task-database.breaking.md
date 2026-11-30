Back up the task database before upgrading to virtual tasks

Virtual tasks upgrade the task database to schema 43. Older CyDo versions cannot open the upgraded database. Before upgrading, stop CyDo and back up `cydo.db` together with `cydo.db-wal` and `cydo.db-shm` if those files exist. The default data directory is `~/.local/share/cydo/`. For a legacy installation, the database is `data/cydo.db` under the server's working directory, with its sidecar files in the same directory.

To roll back, stop CyDo and remove the upgraded database's `cydo.db-wal` and `cydo.db-shm` files if present. Restore `cydo.db` and any sidecar files from the backup to their original directory, then start the older version.
