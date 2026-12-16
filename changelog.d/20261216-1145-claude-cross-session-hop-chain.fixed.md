Claude sessions that received a cross-session message mid-turn load again

Claude Code logs the incoming `hop-chain` attribute on `enqueue` records for cross-session messages, but strips that attribute before storing the queued message that later appears on `remove` and `queued_command` records. CyDo now matches each cross-session enqueue against its raw text and, when the text parses as Claude's cross-session wrapper, its `hop-chain`-stripped form, preferring the raw text so history loading attributes these messages instead of failing.
