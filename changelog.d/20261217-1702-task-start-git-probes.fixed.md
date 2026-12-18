The server no longer freezes while a task starts on a slow disk

Starting or resuming a task resolves the checkout’s Git metadata in the background, so other tasks and browser tabs stay responsive. CyDo refuses archive requests while a task’s session is still starting, just as it does for a running session.
