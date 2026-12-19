Codex keeps the task mode reminder when compaction ends before it can be delivered

If a Codex turn ended during compaction, CyDo could drop the task mode reminder with an error or start an extra turn to deliver it. CyDo now keeps the reminder pending and steers it into the next turn started by a message, wake, or other action. The Compact button follows the same rule.
