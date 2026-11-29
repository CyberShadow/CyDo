export const toolInputFields = [
  {
    name: "Grep",
    input: { pattern: "needle", output_mode: "content" },
    field: "output_mode: content",
  },
  {
    name: "CreateTask",
    toolServer: "cydo",
    input: { prompt: "Investigate the build", start: false },
    field: "start: false",
  },
  {
    name: "Agent",
    input: { prompt: "Check the build", description: "Build review" },
    field: "description: Build review",
  },
  {
    name: "SendMessage",
    input: { type: "message", recipient: "worker", summary: "Build ready" },
    field: "summary: Build ready",
  },
  {
    name: "TodoWrite",
    input: {
      todos: [{ status: "pending", content: "Build", activeForm: "Building" }],
    },
    field: "activeForm: Building",
  },
];
