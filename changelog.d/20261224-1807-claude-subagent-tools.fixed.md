Claude background sub-agents can finish after a refused CyDo task tool call

CyDo now refuses WaitUntil, Handoff, SwitchMode, Request, Task and AskUserQuestion calls from Claude native sub-agents. The refusal tells the sub-agent to report back to its parent. The main agent can still use these tools to manage the CyDo task.
