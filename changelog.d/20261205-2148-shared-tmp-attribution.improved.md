Disk cleanup requests identify who created shared temporary files when possible

When a task runs alone or overlaps only with its sub-tasks, the cleanup request identifies those files and asks the task to remove what it no longer needs. If other tasks overlapped, the request continues to ask the task to remove only files it created.
