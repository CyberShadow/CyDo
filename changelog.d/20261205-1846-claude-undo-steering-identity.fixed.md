Claude tasks no longer reject their history after undoing a turn that absorbed steering messages

If CyDo was still reading transcript rows from the undone turn, a queued message could keep its submission identity after undo. A later merged send reusing that identity could make CyDo reject the task's history.

CyDo now shows the undo in progress until Claude mirrors the rewind. It rebuilds history through that marker and then processes later rows against the rebuilt history.
