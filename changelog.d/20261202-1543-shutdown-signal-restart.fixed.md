Shutdown no longer spuriously interrupts agent launches

The backend restarts interrupted system calls during agent launch when it receives a shutdown signal. This prevents shutdown from causing an otherwise valid launch to fail.
