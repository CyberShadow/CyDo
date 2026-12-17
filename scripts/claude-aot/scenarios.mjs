const request = (subtype) => ({
  type: "control_request",
  request_id: subtype,
  request: { subtype },
});

const success = (frame) =>
  frame.type === "result" && frame.subtype === "success";

function prompt(text, options) {
  return {
    frames: [
      request("initialize"),
      { type: "user", message: { role: "user", content: text } },
    ],
    journal: true,
    terminal: (frames) => frames.some(success),
    ...options,
  };
}

function toolResultHas(frames, marker) {
  return frames.some(
    (frame) =>
      frame.type === "user" &&
      Array.isArray(frame.message.content) &&
      frame.message.content.some(
        (block) =>
          block.type === "tool_result" &&
          JSON.stringify(block.content).includes(marker),
      ),
  );
}

const completed = (frame) =>
  frame.type === "system" &&
  frame.subtype === "task_notification" &&
  frame.status === "completed";

const mcpTool = "mcp__cydo__CreateWorktree";
const controlSubtypes = ["initialize", "get_binary_version", "dump_schema"];

export const deadlineMs = 30_000;

export const scenarios = {
  plain: prompt('reply with "fixture text"', {
    marker: "fixture text",
    hasMarker: (frames, marker) =>
      frames.some((frame) => success(frame) && frame.result?.includes(marker)),
  }),
  bash: prompt("run command echo bash-fixture-marker", {
    tools: ["Bash"],
    marker: "bash-fixture-marker",
    hasMarker: toolResultHas,
  }),
  detached: prompt("run detached command sleep 0.2 && echo finished", {
    tools: ["Bash"],
    terminal: (frames) =>
      frames.some(completed) && frames.filter(success).length >= 2,
  }),
  mcp: prompt("call create worktree", {
    mcp: true,
    tools: [mcpTool],
    marker: "mcp-fixture-marker",
    hasMarker: toolResultHas,
    validate: (frames) =>
      frames.some(
        ({ direction, frame }) =>
          direction === "stdin" &&
          frame.type === "control_response" &&
          frame.response.response?.behavior === "allow",
      )
        ? undefined
        : "missing MCP permission round trip",
  }),
  controls: {
    frames: controlSubtypes.map(request),
    journal: false,
    terminal: (frames) =>
      frames.filter((frame) => frame.type === "control_response").length >= 3,
    validate: (frames) => {
      const responses = frames
        .filter(
          ({ direction, frame }) =>
            direction === "stdout" && frame.type === "control_response",
        )
        .map(({ frame }) => frame.response);
      for (const id of controlSubtypes) {
        const subtype = id === "dump_schema" ? "error" : "success";
        if (
          !responses.some(
            (response) =>
              response.request_id === id && response.subtype === subtype,
          )
        )
          return `expected ${subtype} response for ${id}`;
      }
    },
  },
};
