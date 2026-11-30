Let agents create top-level task drafts

In the caller's task type, list the allowed user entry points under `creatable_entry_points`. Set `default: true` on one enabled edge to let `CreateTask` omit its `entry_point` argument. Follow the creator’s live task chip to return to the originating task.

Commits: ae15a6a1 cdc5c3fa 4ff5c1c3 bcc95b6d ef5dbf29
