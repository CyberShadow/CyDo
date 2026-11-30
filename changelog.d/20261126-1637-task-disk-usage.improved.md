Let tasks clean up excess disk usage before finishing

Set `disk_cleanup_threshold_bytes` to change the default threshold of 10 MiB. When a task's last turn succeeds and another live task is waiting for its result, CyDo can ask it once to clean up before completing. The check includes files created in shared `/tmp`, and a single referenced Nix closure can also reach the threshold.

Commits: 07bab1be 775ed72a 9e95c522
