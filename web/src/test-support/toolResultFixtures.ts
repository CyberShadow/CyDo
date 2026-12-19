// Command and result from tests/data/opencode/shell-exit.sse.ndjson:10 and :16.
// The driver joins the two text parts with a newline.
export const opencodeShellExit = {
  command: "echo partial; exit 3",
  content: "partial\n\nExit code: 3",
  toolResult: { status: "completed", truncated: false, exit: 3 },
};
