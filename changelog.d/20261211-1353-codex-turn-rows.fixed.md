Codex output from an earlier turn no longer merges into the next turn's message

When Codex reported activity for a turn after a newer turn had started, or after the turn had ended (for example a sub-agent finishing), the live conversation showed it inside the newer turn's assistant message, and a compaction from the older turn could set or clear the newer turn's status. Each assistant message now holds one turn's output, late updates still reach the message they belong to, and compaction status follows the running turn.

Late activity that is already visible stays above the next user prompt. A background command that finishes after another prompt still completes in its original tool block.
