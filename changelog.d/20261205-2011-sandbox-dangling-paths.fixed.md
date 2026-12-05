Skip dangling sandbox paths with a warning

A configured sandbox path with a missing symlink target previously aborted task launch or workspace discovery. CyDo now warns about the configured path and skips its mount, including when a chain of symlinks leads to a missing target.
