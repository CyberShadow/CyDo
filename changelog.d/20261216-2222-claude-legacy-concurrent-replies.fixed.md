Claude sessions where an older Claude Code ran two replies at once load again

Sessions recorded by Claude Code 2.1.32 to 2.1.56, where a prompt sent during a running turn made the CLI stream two replies at the same time, failed to load with "Claude API message records must be contiguous among boundaries". They now load and can be resumed. The two replies appear as alternating assistant rows in the order they were written. Undo and fork are not offered on those interleaved replies.
