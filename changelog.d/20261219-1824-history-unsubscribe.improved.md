Browser tabs stop receiving updates for tasks they no longer show

When a task leaves the rendered-task cache, the tab unsubscribes so idle history can be released from server memory. Switching back catches up from the history the tab kept when the server can still resume it.
