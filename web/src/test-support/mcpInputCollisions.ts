export const mcpInputCollisions = [
  {
    name: "Inspect",
    input: { todos: [null], output_mode: "records", file_path: "/input.json" },
  },
  { name: "TodoWrite", input: { todos: [null] } },
  {
    name: "Write",
    input: { file_path: "/input.json", content: { records: [1, 2] } },
  },
  {
    name: "Glob",
    input: { pattern: "*.json", path: "/data", output_mode: "records" },
  },
  {
    name: "Grep",
    input: { pattern: "record", path: "/data", output_mode: "records" },
  },
  {
    name: "glob",
    input: { pattern: "*.json", path: "/data", output_mode: "records" },
  },
  {
    name: "grep",
    input: { pattern: "record", path: "/data", output_mode: "records" },
  },
];
