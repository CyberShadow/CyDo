Answer questions from MCP servers

When an MCP server used by a Claude or OpenCode task asks you to fill in a form or open a link, CyDo now shows it in the task and sends your answer back. You can submit or dismiss it. Claude also supports declining. OpenCode accepts empty forms automatically. If OpenCode refuses an answer, the form keeps your draft so you can correct it and resubmit.

What you type into a form is kept while the request is open: it survives a page reload and a permission prompt taking the form's place, and shows in your other tabs.

An unanswered request is cancelled after `permissions.prompt_timeout` (default 120 seconds). The countdown starts once the form is visible, and editing it or pressing the button beside the countdown stops it. The permission policy does not affect these requests.

The server's own limit on how long a tool call may run still applies while the form is open, and a server can still reject an answer that breaks a pattern rule CyDo is not told about.
