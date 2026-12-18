// Shared pattern matching module for mock API servers.
// Imported by server.mjs (Claude/Codex) and copilot-proxy.mjs (Copilot).

import { existsSync, watch } from "node:fs";

const historyResumePrefix = "History resume prefix";
const historyResumeChunks = [" é😀", ' "quoted" \\ path\n', "second line"];
export const historyResumeText =
  historyResumePrefix + historyResumeChunks.join("");

export function holdResponseUntilFile(stream, filename, respond) {
  const workspace = "/tmp/cydo-test-workspace";
  const marker = `${workspace}/${filename}`;
  const release = () => {
    if (!existsSync(marker) || stream.writableEnded || stream.destroyed) return;
    watcher.close();
    respond();
  };
  const watcher = watch(workspace, release);
  stream.once("close", () => watcher.close());
  release();
}

export function holdHistoryResume(stream, writeDelta, finish) {
  writeDelta(historyResumePrefix);
  holdResponseUntilFile(stream, "history-resume-tail.release", () => {
    for (const chunk of historyResumeChunks) writeDelta(chunk);
    holdResponseUntilFile(stream, "history-resume-end.release", finish);
  });
}

export const waitForBackgroundCommandsRelease =
  "while [ ! -f /tmp/cydo-test-workspace/background-commands.release ]; do sleep 0.1; done";

// Match a user text against known patterns and return a structured intent.
// Returns one of:
//   { type: "text", text: string }
//   { type: "shell", command: string }
//   { type: "background_shell", command: string }
//   { type: "tool_call", name: string, input: object }
//   { type: "stall" }  — keep the LLM connection open indefinitely (for kill tests)
//
export const stallBeforeHeaders = "stall session before response headers";

// A prompt containing `stallOnFollowupMarker` makes the follow-up request of
// its turn stall instead of finishing: Claude's request after an interrupted
// tool call, Codex's request after a tool's output (e.g. an answered
// question). Tests use it to hold a resumed turn open while they observe it.
export const stallOnFollowupMarker = "stall-on-followup";

function stripTaskFraming(body) {
  const marker = "\n[END TASK DESCRIPTION]\n\n[TASK PROMPT]\n";
  const start = body.indexOf(marker);
  return start === -1 ? body : body.slice(start + marker.length);
}

export function matchUsageHeadersFixture(userText) {
  const latest = userText?.trim() ?? "";
  const sessionStart =
    /^\[SYSTEM: Session start: (blank|agentic|direct|isolated)\]\n\n([\s\S]*)\n\n\[\/SYSTEM\]$/.exec(
      latest,
    );
  // Strip the standard entry-point preface from the first user request.
  let prompt = latest;
  if (sessionStart) {
    const [, entryPoint, framedBody] = sessionStart;
    const body = stripTaskFraming(framedBody);
    const separator = "The user's request follows.\n\n" + "-".repeat(80) + "\n\n";
    const start = entryPoint === "blank" ? -1 : body.indexOf(separator);
    prompt = start === -1 ? body.trim() : body.slice(start + separator.length).trim();
  }
  return /^usage headers fixture (5h|7d|codex-week|codex-spark)$/i
    .exec(prompt)?.[1].toLowerCase();
}

function textParts(parts, readText) {
  return parts.map(readText).filter((text) => typeof text === "string" && text.length > 0);
}

export function messageTextBlocks(content) {
  if (typeof content === "string") return content.length ? [content] : [];
  return textParts(content ?? [], (block) => block.type === "text" ? block.text : undefined);
}

export function responsesTextBlocks(item) {
  if (typeof item.content === "string") return item.content.length ? [item.content] : [];
  const type = item.role === "assistant" ? "output_text" : "input_text";
  return textParts(item.content, (part) => part.type === type ? part.text : undefined);
}

export function geminiTextBlocks(parts) {
  return textParts(parts, (part) => part.text);
}

function contextMessages(request) {
  let messages;
  if (Array.isArray(request.contents)) {
    messages = request.contents.map(({ role, parts }) => ({
      role: role === "model" ? "assistant" : role,
      text: geminiTextBlocks(parts).join("\n"),
    }));
  } else if (Array.isArray(request.messages)) {
    messages = request.messages.map(({ role, content }) => ({
      role,
      text: messageTextBlocks(content).join("\n"),
    }));
  } else if (Array.isArray(request.input)) {
    messages = request.input
      .filter(({ type }) => type === "message")
      .map((item) => ({
        role: item.role,
        text: responsesTextBlocks(item).join("\n"),
      }));
  }
  if (!messages?.some(({ role }) => typeof role === "string")) {
    throw new Error("Role-qualified context checks require a recognized message list");
  }
  return messages;
}

export function matchesContext(request, checks) {
  const messages = checks.some(({ role }) => role) ? contextMessages(request) : undefined;
  const serialized = checks.some(({ role }) => !role) ? JSON.stringify(request) : undefined;
  return checks.every(({ present, role, text }) => {
    const found = role
      ? messages.some((message) => message.role === role && message.text.includes(text))
      : serialized.includes(text);
    return found === present;
  });
}

function parseContextChecks(text) {
  return Array.from(
    text.matchAll(/check context (contains|omits) (?:(user|assistant) )?([A-Za-z0-9+/]+=*)/gi),
    ([, operation, role, marker]) => ({
      role: role?.toLowerCase(),
      present: operation.toLowerCase() === "contains",
      text: Buffer.from(marker, "base64").toString("utf8"),
    }),
  );
}

export function matchPattern(userText, messageBlocks, usageFixture = matchUsageHeadersFixture(userText)) {
  if (userText === "load send tool")
    return {
      type: "tool_call",
      name: "ToolSearch",
      input: { query: "select:SendMessage" },
    };
  const revive = /^send to ([a-f0-9]+)$/.exec(userText);
  if (revive)
    return {
      type: "tool_call",
      name: "SendMessage",
      input: {
        to: revive[1],
        message: "Reply exactly with REVIVED_CHILD_MARKER",
        summary: "Continue child",
      },
    };

  if (/codex reasoning summary fixture/i.test(userText)) {
    return {
      type: "text",
      text: "reasoning-summary-fixture-done",
      reasoningSummary: [
        "**Planning detailed gate reporting**",
        "**Evaluating test execution via Nix flake**",
      ],
    };
  }

  if (/narration fixture/i.test(userText)) {
    return {
      type: "narration",
      reasoning: "private reasoning about the fixture",
      narration: "Checking the fixture before answering.",
      text: "narration-fixture-done",
    };
  }

  // Suggestion generation — must be checked before other patterns
  // because the prompt contains abbreviated history that may match them.
  // Uses includes() because Copilot prepends <current_datetime>...</current_datetime>
  // before the actual content, so startsWith() would fail.
  if (userText.includes("[SUGGESTION MODE:")) {
    if (process.env.MOCK_SUGGESTIONS) {
      return { type: "text", text: process.env.MOCK_SUGGESTIONS };
    }
    // Extract the [Session: ...] header so tests can assert on its content.
    const headerMatch = userText.match(/\[Session: [^\]]*\]/);
    const header = headerMatch ? headerMatch[0] : "no session header";
    // Extract the conversation body (everything after "Conversation:\n")
    // so tests can assert on assistant entries (A: ...) too.
    const convStart = userText.indexOf("Conversation:\n");
    const convBody =
      convStart >= 0
        ? userText.slice(convStart + "Conversation:\n".length).trim()
        : "";
    return {
      type: "text",
      text: JSON.stringify(["run the tests", header, convBody]),
    };
  }

  // Title generation subprocess — extract a recognizable title from the prompt.
  // Uses includes() for the same reason as SUGGESTION MODE above.
  if (userText.includes("Generate a concise title")) {
    if (userText.includes("title-switch-overlap-fixture")) {
      return { type: "held_title", text: "Overlapping Title Survived" };
    }
    const innerMatch = userText.match(/reply with "([^"]*)"/i);
    return { type: "text", text: innerMatch ? innerMatch[1] : "Test Task" };
  }

  if (usageFixture) {
    return { type: "text", text: `usage-headers-${usageFixture}` };
  }

  if (/\bstream held Claude echo fixture\b/.test(userText)) {
    return { type: "history_resume_echo" };
  }

  if (/\bstream held history resume fixture\b/.test(userText)) {
    return { type: "history_resume" };
  }

  // Semantic-shell section fixtures should match even when nested inside
  // system-wrapped prompts (Codex/Copilot can wrap these differently).
  if (/semantic shell sections fallback/i.test(userText))
    return {
      type: "shell",
      command:
        "sed -n '1,12p' /tmp/tests/harness-ui/semantic-shell.spec.ts\nprintf '\\n--- section ---\\n'\nsed -n '13,24p' /tmp/tests/harness-ui/semantic-shell.spec.ts\nprintf '\\n--- section ---\\n'\nsed -n '25,36p' /tmp/tests/harness-ui/semantic-shell.spec.ts",
    };

  if (/semantic shell sections/i.test(userText))
    return {
      type: "shell",
      command:
        "sed -n '1,1p' /tmp/tests/harness-ui/semantic-shell.spec.ts\nprintf '\\n--- section ---\\n'\nsed -n '1,1p' /tmp/tests/harness-ui/semantic-shell.spec.ts",
    };

  // [SYSTEM: Follow-up question from parent task (qid=N)] — backend wraps Ask
  // messages in SYSTEM tags. Extract qid from the subject and respond with Answer.
  {
    let m = userText.match(
      /\[SYSTEM: Follow-up question from parent task \(qid=(\d+)\)\][\s\S]*deferred-test/,
    );
    if (m)
      return {
        type: "multi_tool_call",
        tool_calls: [
          {
            name: "mcp__cydo__Answer",
            input: { qid: parseInt(m[1]), message: "deferred-answer-result" },
          },
          {
            name: "Bash",
            input: {
              command: "echo post-answer-work",
              description: "Post-answer work",
            },
          },
        ],
      };
    m = userText.match(
      /\[SYSTEM: Follow-up question from parent task \(qid=(\d+)\)\]/,
    );
    if (m)
      return {
        type: "tool_call",
        name: "mcp__cydo__Answer",
        input: { qid: parseInt(m[1]), message: "follow-up-answered" },
      };
    // A singleton request reaches the integrator as a question that names the
    // requesting task's working directory.
    m = userText.match(
      /\[SYSTEM: Question from task \d+ \(qid=(\d+)\)\][\s\S]*land-test-(\w+)[\s\S]*sent with mcp__cydo__Request to `integrator`\. The requesting task works in `\//,
    );
    if (m)
      return {
        type: "tool_call",
        name: "mcp__cydo__Answer",
        input: { qid: parseInt(m[1]), message: `landed-${m[2]}` },
      };
    m = userText.match(
      /\[SYSTEM: Question from task \d+ \(qid=(\d+)\)\][\s\S]*(non-direct question|restart-follow-up)/,
    );
    if (m)
      return {
        type: "tool_call",
        name: "mcp__cydo__Answer",
        input: {
          qid: parseInt(m[1]),
          message: m[2] === "restart-follow-up" ? "follow-up-answered" : "non-direct-answer",
        },
      };
    // A parent Ask queued while the child's restart-recovery turn is still
    // running is delivered at turn end in the ordinary form (the child is not
    // terminal yet). The completed-child form is answered by the generic
    // follow-up matcher above.
    m = userText.match(
      /\[SYSTEM: Question from task \d+ \(qid=(\d+)\)\][\s\S]*restart-follow-up/,
    );
    if (m)
      return {
        type: "tool_call",
        name: "mcp__cydo__Answer",
        input: { qid: parseInt(m[1]), message: "follow-up-answered" },
      };
  }

  // Echo the first line so tests can verify which wake reason reached the agent.
  {
    const m = userText.match(/\[SYSTEM: Wait ended\]\s*([^\n]+)/);
    if (m) return { type: "text", text: `woke: ${m[1].trim()}` };
  }

  // [SYSTEM: Task prompt / Session start / Mode switch / Handoff] wraps
  // executable content. Extract the body and re-match so task-level patterns
  // (call task, reply with, stall, etc.) remain visible to the mock.
  // Newer CyDo builds encode label detail in the subject:
  //   [SYSTEM: Task prompt: <task_type>]
  //   [SYSTEM: Session start: <entry_point_or_task_type>]
  //   [SYSTEM: Mode switch: <task_type>]
  //   [SYSTEM: Handoff: <task_type>]
  // Keep matching both legacy and subject-encoded forms.
  // No ^ or $ anchors: Copilot prepends <current_datetime> before the tag.
  // \n{2,} before [/SYSTEM]: the body may end with a trailing newline from
  // the prompt template, producing three newlines before the closing tag.
  {
    const m = userText.match(
      /\[SYSTEM: (?:(?:Task prompt|Session start|Mode switch|Handoff)(?:: [^\]\n]+)?)\]\n\n([\s\S]*)\n{2,}\[\/SYSTEM\]/,
    );
    if (m) {
      if (process.env.MOCK_STALL_SYSTEM) return { type: "stall" };
      return matchPattern(stripTaskFraming(m[1]), messageBlocks);
    }
  }

  // [SYSTEM: Sub-task "..." (tid=N) is waiting for your answer (qid=M)]
  // When the body contains "switch-mode-question", this is the post-SwitchMode reminder
  // from the switchmode-after-child-asks fixture. Extract qid and answer.
  {
    const m = userText.match(
      /\[SYSTEM: Sub-task "[^"]*" \(tid=\d+\) is waiting for your answer \(qid=(\d+)\)\][\s\S]*switch-mode-question/,
    );
    if (m)
      return {
        type: "tool_call",
        name: "mcp__cydo__Answer",
        input: { qid: parseInt(m[1]), message: "switch-mode-answer" },
      };
  }

  // Backend restart nudge and other system injections — acknowledge with Done.
  // Uses includes() for the same reason as SUGGESTION MODE above.
  // When MOCK_STALL_SYSTEM is set, stall instead (for screenshot chain tasks).
  if (userText.includes("[SYSTEM:")) {
    if (process.env.MOCK_STALL_SYSTEM) return { type: "stall" };
    return { type: "text", text: "Done." };
  }

  let match;

  match = userText.trim().match(/^spawn child then wait(?:\s+([\s\S]+))?$/);
  if (match)
    return { type: "spawn_child_then_wait", message: match[1] ?? "SPIKE_CHILD" };

  match = userText.trim().match(/^spawn child(?:\s+([\s\S]+))?$/);
  if (match) return { type: "spawn_child", message: match[1] ?? "SPIKE_CHILD" };

  if (userText.trim() === "SPIKE_APPROVE") return { type: "child_approval" };

  if (/sequential required commit children/i.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: "test_commit_child_require",
            description: "first required commit",
            prompt:
              "run command echo first > first-required.txt && git add first-required.txt && git commit -m first-required",
          },
        ],
      },
    };

  // Task-creation patterns must come before "reply with" and "run command"
  // because a task prompt like "call task research reply with X" contains
  // "reply with" as a substring, which would otherwise match first.
  // "call task" (singular) must come before "call N tasks" (plural) so that
  // nested prompts like "call task X call 2 tasks Y Z" match correctly.

  // Codex file-viewer deterministic fixtures
  // Keep these before broad "call task ..." matching because codex prompts
  // include instruction text that can otherwise shadow these fixtures.
  if (/codex filechange create fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Add File: tmp/codex-fileviewer-create.txt\n+hello from create fixture\n*** End Patch\n",
      },
    };
  }
  if (/codex filechange update fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Update File: tmp/codex-fileviewer-create.txt\n@@\n-hello from create fixture\n+hello from update fixture\n*** End Patch\n",
      },
    };
  }
  if (/codex markdown partial first hunk fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Update File: tmp/codex-rendered-fragments.md\n@@ -1,3 +1,3 @@\n # Existing title\n-old first paragraph\n+first collected fragment\n keep line\n*** End Patch\n",
      },
    };
  }
  if (/codex markdown partial second hunk fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Update File: tmp/codex-rendered-fragments.md\n@@ -20,3 +20,3 @@\n ## Existing later section\n-old second paragraph\n+second collected fragment\n keep later line\n*** End Patch\n",
      },
    };
  }
  if (/codex markdown add fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Add File: tmp/codex-inline-preview.md\n+# Inline Preview\n+\n+This is **markdown** from Codex.\n*** End Patch\n",
      },
    };
  }
  if (/codex markdown fence add fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Add File: tmp/codex-fence-preview.md\n+```sh\n+echo 'This opening fence contains a long line that extends across the nested Markdown preview and past the corner controls.'\n+```\n+\n+After the fence.\n*** End Patch\n",
      },
    };
  }
  if (/codex markdown update fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Update File: tmp/codex-inline-preview.md\n@@ -1,3 +1,3 @@\n-# Inline Preview\n+# Inline Preview Updated\n \n-This is **markdown** from Codex.\n+This is **updated markdown** from Codex.\n*** End Patch\n",
      },
    };
  }
  if (/codex markdown ambiguous fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Update File: tmp/codex-inline-preview.md\n@@ -1,1 +1,1 @@\n*broken-line\n*** End Patch\n",
      },
    };
  }
  if (/codex markdown mixed multi-file fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Add File: tmp/multi-preview.md\n+# Multi Markdown\n+\n+first paragraph\n*** Update File: tmp/multi-preview.txt\n@@ -1 +1 @@\n-old text\n+new text\n*** End Patch\n",
      },
    };
  }
  if (/codex filechange delete fixture/i.test(userText)) {
    return {
      type: "tool_call",
      name: "apply_patch",
      input: {
        input:
          "*** Begin Patch\n*** Delete File: tmp/codex-fileviewer-create.txt\n*** End Patch\n",
      },
    };
  }

  if (/call create worktree/i.test(userText))
    return { type: "tool_call", name: "mcp__cydo__CreateWorktree", input: {} };

  match = userText.match(/call create task ([^|]+)\|(.*)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__CreateTask",
      input: { title: match[1].trim(), prompt: match[2].trim() },
    };

  // "call task <type> <prompt>" → MCP Task tool call (create sub-task)
  // Checked before "call N tasks" so "call task X call 2 tasks Y Z" nests correctly.
  match = userText.match(/call task (\S+) (.*)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: match[1].trim(),
            prompt: match[2].trim(),
            description: "Test task",
          },
        ],
      },
    };

  // "call N tasks <type> <prompt>" → MCP Task tool call (create multiple sub-tasks)
  match = userText.match(/call (\d+) tasks (\S+) (.*)/is);
  if (match) {
    const count = parseInt(match[1]);
    const type = match[2].trim();
    const prompt = match[3].trim();
    const tasks = [];
    for (let i = 0; i < count; i++) {
      tasks.push({
        task_type: type,
        prompt,
        description: `Test task ${i + 1}`,
      });
    }
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: { tasks },
    };
  }

  // "call eager ask <tid> <message>" → Ask streamed as the first block of a
  // message whose second tool_use block keeps trickling for ~25s. Exercises
  // Claude Code's eager mid-stream tool dispatch: the Ask executes while the
  // asker's own turn is still streaming.
  match = userText.match(/call eager ask (\d+) (.+)/is);
  if (match)
    return {
      type: "eager_ask",
      tid: parseInt(match[1]),
      message: match[2].trim(),
    };

  // "call land <message>" → Request (ask the project's integrator)
  match = userText.match(/call land (.+)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__Request",
      input: { to: "integrator", message: match[1].trim() },
    };

  // "call ask <tid> <message>" → Ask with specific tid
  // Must come before "call ask <message>" to avoid capturing tid as message text.
  match = userText.match(/call ask (\d+) (.+)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__Ask",
      input: { message: match[2].trim(), tid: parseInt(match[1]) },
    };

  // "call ask <message>" → Ask parent (no tid)
  match = userText.match(/call ask (.+)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__Ask",
      input: { message: match[1].trim() },
    };

  // "call answer <qid> <message>" → Answer a question
  match = userText.match(/call answer (\d+) (.+)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__Answer",
      input: { qid: parseInt(match[1]), message: match[2].trim() },
    };

  // (Follow-up from parent patterns handled above, before the [SYSTEM:] check.)

  // "call mixed batch <type>" → two tasks with different behavior
  match = userText.match(/call mixed batch (\S+)/i);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: match[1],
            prompt: 'reply with "normal-child-done"',
            description: "Normal child",
          },
          {
            task_type: match[1],
            prompt: "call ask what approach should I use?",
            description: "Questioning child",
          },
        ],
      },
    };

  // "call active-child-test" → one stalling child + one questioning child
  if (/call active-child-test/i.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: "research",
            prompt: userText.includes("with held sibling")
              ? 'reply with "held-sibling-done" copilot-response-gate=answer-sibling'
              : "stall session",
            description: "Stalling child",
          },
          {
            task_type: "research",
            prompt: "call ask am I doing this right?",
            description: "Questioning child",
          },
        ],
      },
    };

  // One or two children stay busy while another releases the parent's Task carrier.
  match = userText.match(
    /\bcall held-question-test (\/[\w./-]+)(?: (\/[\w./-]+))?(?=\s|$)/,
  );
  if (match) {
    const tasks = [
      {
        task_type: "research",
        prompt: `run held-question gate ${match[1]}`,
        description: "Busy child",
      },
    ];
    if (match[2])
      tasks.push({
        task_type: "research",
        prompt: `run held-question gate ${match[2]}`,
        description: "Second busy child",
      });
    tasks.push({
      task_type: "research",
      prompt: "call ask am I doing this right?",
      description: "Questioning child",
    });
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: { tasks },
    };
  }

  // "call busy-child-test" → two children:
  //   - child A (tid+1): creates a grandchild that stalls → becomes "waiting"
  //   - child B (tid+2): asks parent → makes parent's Task return early
  // The grandchild gets the next tid after both children are allocated.
  if (/call busy-child-test/i.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: "research",
            prompt: "call task research stall session",
            description: "Busy child",
          },
          {
            task_type: "research",
            prompt: "call ask any updates?",
            description: "Helper child",
          },
        ],
      },
    };

  // "call partial-restart-batch" → two children with staggered completion:
  //   - child A completes quickly before the backend restart
  //   - child B is still running at restart time and completes after recovery
  if (/call partial-restart-batch(?!-with-ask)/i.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: "research",
            prompt: 'reply with "first-child-done"',
            description: "Fast child",
          },
          {
            task_type: "research",
            prompt: "run command sleep 20 && echo second-child-done",
            description: "Slow child",
          },
        ],
      },
    };

  if (/call waiting background resume fixture/i.test(userText))
    return {
      type: "background_shell",
      command:
        "mkfifo /tmp/cydo-test-workspace/waiting-background-resume.fifo && read release < /tmp/cydo-test-workspace/waiting-background-resume.fifo && echo waiting-background-released",
    };


  // The first requested child waits in Ask while the second completes.
  if (/call partial-restart-batch-with-ask/i.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: "research",
            prompt: "call ask 2 restart-answer-pending",
            description: "Waiting child",
          },
          {
            task_type: "research",
            prompt: 'reply with "first-child-done"',
            description: "Fast child",
          },
        ],
      },
    };

  // "spawn task <prompt>" → Claude's built-in Task tool (triggers native sub-agent)
  match = userText.match(/spawn task (.*)/is);
  if (match)
    return {
      type: "tool_call",
      name: "Task",
      input: {
        description: match[1].startsWith("spawn task ")
          ? "probe parent"
          : "test subtask",
        prompt: match[1].trim(),
        subagent_type: "general-purpose",
        // Claude Code ≥2.1.2xx defaults native sub-agents to async
        // ("Async agent launched"); this test exercises the synchronous
        // nested-rendering flow.
        run_in_background: false,
      },
    };

  const messageText = messageBlocks.join("\n");
  if (messageText.includes("AUTONOMOUS_REMINDER_PROBE"))
    return { type: "check_autonomous_reminder" };
  const contextChecks = parseContextChecks(messageText);
  if (contextChecks.length) return { type: "check_context", contextChecks };

  // "check user text contains <base64>" — check if decoded string appears in
  // the final user message text itself (proves prompt text arrived via input).
  match = userText.match(/check user text contains ([A-Za-z0-9+/]+=*)/i);
  if (match) return { type: "check_user_text", needle: match[1] };

  // Autonomous compaction reminder fixture: force a SwitchMode tool call with
  // a huge token count so the follow-up keep-context continuation compacts
  // without any additional user message.
  if (/autonomous compaction reminder fixture/i.test(userText))
    return { type: "autonomous_compaction_switchmode" };

  // Decompose continuation fixture: if the resumed keep-context prompt uses the
  // strengthened decompose handoff instructions, dispatch a deterministic
  // sub-task.
  if (
    userText.includes("`mcp__cydo__SwitchMode` to `decompose` succeeded.") &&
    userText.includes("You are already in decompose mode.") &&
    userText.includes("Do not re-run triage")
  ) {
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: "research",
            prompt: 'reply with "decompose-child-created"',
            description: "Decompose child",
          },
        ],
      },
    };
  }

  // "semantic shell cat <path>" — run cat on a file for semantic shell tests
  match = userText.match(/semantic shell cat (\S+)/i);
  if (match) return { type: "shell", command: `cat ${match[1]}` };

  // "semantic shell nl <path>" — run nl on a file
  match = userText.match(/semantic shell nl (\S+)/i);
  if (match) return { type: "shell", command: `nl -ba ${match[1]}` };

  // "semantic shell heredoc" — cat heredoc writing markdown
  if (/semantic shell heredoc/i.test(userText))
    return {
      type: "shell",
      command:
        "cat > /tmp/test-output.md <<EOF\n# Hello World\n\nThis is **markdown** content.\nEOF",
    };

  if (/semantic shell compound heredoc/i.test(userText))
    return {
      type: "shell",
      command: "cd /tmp && python3 - <<'EOF'\nprint(1)\nEOF\ngit diff | cat",
    };

  if (/rich export rendering fixture/i.test(userText))
    return {
      type: "text",
      text: [
        "rich-export-marker",
        "",
        "```rust",
        "fn main() {",
        '    println!("rust-export-marker");',
        "}",
        "```",
        "",
        "```jq",
        ".a | select(.b)",
        "```",
        "",
        "```mermaid",
        "graph TD",
        "  Export[Export] --> Ready[Ready]",
        "```",
      ].join("\n"),
    };

  if (/semantic shell env heredoc/i.test(userText))
    return {
      type: "shell",
      command: "env FOO=1 python3 - <<EOF\nprint(1)\nEOF",
    };

  if (/semantic shell inline interpreter/i.test(userText))
    return {
      type: "shell",
      command: `node -e 'console.log("inline-semantic")'`,
    };

  if (/semantic shell multi-level wrapper/i.test(userText))
    return {
      type: "shell",
      command: `bash -lc "bash -lc 'cat README.md'"`,
    };

  // "semantic shell pipe read <path>" — pipe that SHOULD get semantic rendering
  match = userText.match(/semantic shell pipe read (\S+)/i);
  if (match) return { type: "shell", command: `cat ${match[1]} | head -5` };

  // "semantic shell pipe reject <path>" — pipe with unrecognized stage (should NOT get semantic rendering)
  match = userText.match(/semantic shell pipe reject (\S+)/i);
  if (match) return { type: "shell", command: `cat ${match[1]} | rev` };

  // Legacy: "semantic shell pipe <path>" — keep for backwards compatibility
  match = userText.match(/semantic shell pipe (\S+)/i);
  if (match) return { type: "shell", command: `cat ${match[1]} | rev` };

  // "semantic shell diff" — git log -p for semantic diff rendering tests
  if (/semantic shell diff/i.test(userText))
    return { type: "shell", command: "git log -p -1 --no-color -- README.md" };

  // "semantic shell script" — heredoc Python script for semantic script-exec tests
  if (/semantic shell script/i.test(userText))
    return {
      type: "shell",
      command:
        'python3 - <<PY\nimport json\nprint(json.dumps({"result": 42}))\nPY',
    };

  // Compatibility fixture: JSON-looking final text should remain literal
  // summary text instead of being reparsed as a nested CyDo result object.
  if (/reply with json-summary-fixture/i.test(userText)) {
    return {
      type: "text",
      text: '{"qid":3,"message":"**Summary**\\n\\nHello"}',
    };
  }

  if (/semantic shell wrapped python heredoc/i.test(userText))
    return {
      type: "shell",
      command:
        '/run/current-system/sw/bin/zsh -lc "python - <<\'PY\'\nprint(\\"wrapped\\")\nfrom pathlib import Path\ndef _unused():\n    Path(\\"x.md\\").write_text(\\"# T\\n\\n- a\\n\\")\nPY"',
    };

  if (/semantic shell mixed quoted wrapper heredoc/i.test(userText))
    return {
      type: "shell",
      command:
        "/run/current-system/sw/bin/zsh -lc \"cat <<'EOF'\nheredoc body with \\\\\\\"quotes\\\\\\\" and \"'$literal\nEOF'",
    };

  if (/semantic shell mixed quoted markdown heredoc/i.test(userText))
    return {
      type: "shell",
      command: [
        "/run/current-system/sw/bin/zsh -lc \"cat > /tmp/cydo-heredoc-render.md <<'EOF'",
        "# Heredoc Markdown Fixture",
        "",
        "This file was written by a shell heredoc.",
        "",
        '- quoted text: \\"hello world\\"',
        "- literal dollars: \"'$CYDO_NOT_EXPANDED",
        '- inline code: `program --some-flag -y "hello world"`',
        "",
        "```sh",
        'printf \'"\'%s\\\\n\' \\"nested \\\\\\"quote\\\\\\"\\"',
        "\"'```",
        "EOF'",
      ].join("\n"),
    };

  if (/semantic shell mixed quoted svg heredoc/i.test(userText))
    return {
      type: "shell",
      command: [
        "/run/current-system/sw/bin/zsh -lc \"cat > /tmp/cydo-heredoc-render.svg <<'EOF'",
        '<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><text y="20">"\'$literal</text></svg>',
        "EOF'",
      ].join("\n"),
    };

  if (/semantic shell reproduce svg heredoc payload/i.test(userText))
    return {
      type: "shell",
      command:
        'cat > /tmp/cydo-heredoc-render.svg <<\'EOF\'\n<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><rect width="32" height="32" fill="red" /></svg>\nEOF',
    };

  if (/semantic shell quoted wrapper payload/i.test(userText))
    return {
      type: "shell",
      command:
        "/run/current-system/sw/bin/zsh -lc 'program --some-flag -y \"hello world\"'",
    };

  if (/semantic shell rejected dynamic wrapper payload/i.test(userText))
    return {
      type: "shell",
      command: '/run/current-system/sw/bin/zsh -lc "cat $HOME/README.md"',
    };

  if (
    /semantic shell wrapped markdown heredoc directory listing/i.test(userText)
  )
    return {
      type: "shell",
      command:
        "bash -lc \"mkdir -p /tmp/cydo-semantic-shell\ncat > /tmp/cydo-semantic-shell/output.md <<'EOF'\n# Wrapped Markdown\n\nThis is **rendered** markdown.\nEOF\nls -1 /tmp/cydo-semantic-shell\"",
    };

  if (/semantic shell wrapped markdown heredoc/i.test(userText))
    return {
      type: "shell",
      command:
        "bash -lc \"mkdir -p /tmp/cydo-semantic-shell\ncat > /tmp/cydo-semantic-shell/output.md <<'EOF'\n# Wrapped Markdown\n\nThis is **rendered** markdown.\nEOF\nls -l /tmp/cydo-semantic-shell/output.md && sed -n '1,80p' /tmp/cydo-semantic-shell/output.md\"",
    };

  if (/semantic shell rg structured/i.test(userText))
    return {
      type: "shell",
      command: 'grep -n "semantic shell" /tmp/tests/harness-ui/semantic-shell.spec.ts',
    };

  if (/semantic shell rg fallback/i.test(userText))
    return {
      type: "shell",
      command:
        'rg -n -H "semantic shell" /tmp/tests/harness-ui/semantic-shell.spec.ts',
    };

  // "fail with usage limit" → the mock API answers HTTP 429 usage_limit_reached,
  // which the agent binary turns into a terminal turn error.
  // Kept after the "call task ..." patterns so a parent prompt like
  // "call task research fail with usage limit" still creates the sub-task.
  if (/fail with usage limit/i.test(userText))
    return { type: "usage_limit_error" };

  // "reply with "<text>""
  match = userText.match(/reply with "([^"]*)"/i);
  if (match) return { type: "text", text: match[1] };

  if (/text before tool/i.test(userText)) {
    return {
      type: "text_then_tool",
      text: "pre-tool-visible-text",
      name: "mcp__cydo__Bash",
      input: { command: "printf post-tool-result" },
    };
  }

  // "stall session" → keep LLM connection open without completing
  if (/stall session/i.test(userText)) return { type: "stall" };

  // "run parallel commands" — two parallel tool_use blocks in a single response
  if (/fork multi-block rounds fixture/i.test(userText))
    return {
      type: "multi_tool_call",
      tool_calls: [
        { name: "Bash", input: { command: "echo first-round-a" } },
        { name: "Bash", input: { command: "echo first-round-b" } },
      ],
    };

  match = userText.match(/run parallel commands/i);
  if (match)
    return { type: "parallel_shell", commands: ["echo one", "echo two"] };

  // "run quick-yield command <cmd>" — exec_command with yield_time_ms=1
  // (must come before "run background command" to avoid substring match)
  match = userText.match(/run quick-yield command (.+)/i);
  if (match) return { type: "quick_yield_shell", command: match[1].trim() };

  // "run two background commands" — two sequential exec_command with yield_time_ms
  // (must come before single "run background command" to avoid substring match)
  match = userText.match(/run two background commands/i);
  if (match)
    return { type: "background_shell", command: waitForBackgroundCommandsRelease };

  // "run background command <cmd>" — exec_command with short yield_time_ms
  match = userText.match(/run background command (.+)/i);
  if (match) return { type: "background_shell", command: match[1].trim() };

  match = userText.match(/run unsandboxed command (.+)/i);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__UnsandboxedCommand",
      input: {
        command: match[1].trim(),
        description: "Check the host execution context outside the task sandbox",
        cwd: "/tmp/cydo-test-workspace",
        timeout: 540,
      },
    };

  // "run command with timeout <N> <cmd>" — Bash tool call with timeout_ms
  match = userText.match(/run command with timeout (\d+) (.+)/i);
  if (match)
    return {
      type: "timed_shell",
      command: match[2].trim(),
      timeout: parseInt(match[1]),
    };

  // Delay the API response while the real Claude CLI records the submitted
  // user message in JSONL. This makes persisted-history confirmation arrive
  // before Claude's stdout replay for ordering-sensitive integration tests.
  match = userText.match(/run delayed command (.+)/i);
  if (match) return { type: "shell", command: match[1].trim(), delay: 750 };

  // "run detached command <cmd>" — Claude's Bash with run_in_background: the
  // tool returns at once and the CLI starts a turn of its own when the
  // command exits. "run forgotten command <cmd>" starts it the same way; the
  // agent then stops it when reminded that it is still running (server.mjs).
  // An optional " with description <text>" suffix sets the lifecycle label.
  match = userText.match(
    /run (?:detached|forgotten) command (.+?)(?: with description (.+))?$/im,
  );
  if (match)
    return {
      type: "tool_call",
      name: "Bash",
      input: {
        command: match[1].trim(),
        description: match[2]?.trim() ?? "Running command",
        run_in_background: true,
      },
    };

  // "run monitor <cmd>" — Claude's Monitor: the tool returns at once, and the
  // CLI starts a turn of its own for each line the command prints and when it
  // exits.
  match = userText.match(/run monitor (.+)/i);
  if (match)
    return {
      type: "tool_call",
      name: "Monitor",
      input: {
        command: match[1].trim(),
        description: "Watching command",
        timeout_ms: 600000,
        persistent: false,
      },
    };

  match = userText.match(/\brun held-question gate (\/[\w./-]+)(?=\s|$)/);
  if (match)
    return {
      type: "shell",
      command: `until test -f '${match[1]}'; do sleep 0.1; done && echo busy-child-done`,
      waitForExit: true,
    };

  // "run command <cmd>"
  match = userText.match(/run command (.+)/i);
  if (match) {
    const command = match[1].trim();
    // Keep polling Codex's exec session until the End hold test releases it.
    if (
      /^until test -f '[^']+\/end-hold-[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}'; do sleep 0\.1; done && echo end-hold-done$/.test(
        command,
      )
    )
      return { type: "shell", command, waitForExit: true };
    return { type: "shell", command };
  }

  // "edit file <path> replace <old> with <new>"
  match = userText.match(/edit file (\S+) replace (.+?) with (.+)/i);
  if (match)
    return {
      type: "tool_call",
      name: "Edit",
      input: {
        file_path: match[1],
        old_string: match[2],
        new_string: match[3],
      },
    };

  // "create file <path> with content <text>"
  match = userText.match(/create file (\S+) with content (.+)/is);
  if (match)
    return {
      type: "tool_call",
      name: "write_file",
      input: { path: match[1], content: match[2] },
    };

  // "read file <path>"
  match = userText.match(/read file (\S+)/i);
  if (match)
    return { type: "tool_call", name: "read_file", input: { path: match[1] } };

  // "call tool <name>" — invoke an arbitrary MCP or extension tool
  match = userText.match(/call tool ([A-Za-z0-9_.:-]+)/i);
  if (match) return { type: "tool_call", name: match[1], input: {} };

  // "handoff while child asks" — create a research child that calls Ask,
  // then the parent tries Handoff (which should be rejected with a pending-question error).
  // The multi-step handler in server.mjs returns Handoff on the first tool_result,
  // then Answer after the rejection.
  if (/handoff while child asks/i.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: "research",
            prompt: "call ask handoff-test-question",
            description: "Asking child",
          },
        ],
      },
    };

  // "switchmode after child asks" — create a research child that calls Ask,
  // then the parent calls SwitchMode (reproduces the pending-question + mode-switch bug).
  if (/switchmode after child asks/i.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__Task",
      input: {
        tasks: [
          {
            task_type: "research",
            prompt: "call ask switch-mode-question",
            description: "Asking child",
          },
        ],
      },
    };

  // "run orphan then switchmode" — timed bash (tail -f /dev/null) followed by switchmode
  if (/run orphan then switchmode/i.test(userText))
    return { type: "orphan_then_switchmode" };

  // Hold the main response until the matching title one-shot has reached the
  // API, then ask Claude to switch mode while that one-shot is still active.
  if (/title-switch-overlap-fixture/i.test(userText))
    return { type: "switchmode_after_title_started", continuation: "plan" };

  // "call switchmode <continuation>" → MCP SwitchMode tool call
  match = userText.match(/call switchmode (\S+)/i);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__SwitchMode",
      input: { continuation: match[1] },
    };

  match = userText.match(/^call waituntil ([^\n]+)$/im);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__WaitUntil",
      input: JSON.parse(match[1]),
    };

  // "call handoff <continuation> <prompt>" → MCP Handoff tool call
  match = userText.match(/call handoff (\S+) (.*)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__Handoff",
      input: { continuation: match[1].trim(), prompt: match[2].trim() },
    };

  if (/call askuserquestion-overview\b/i.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__AskUserQuestion",
      input: {
        questions: [
          {
            header: "Regions",
            question:
              "Which regions should we include in the quarterly planning report for the team?",
            options: [
              { label: "East, Central", description: "Combined region" },
              { label: "West", description: "Western region" },
            ],
            multiSelect: true,
          },
          {
            header: "Schedule",
            question: "When should the report run?",
            options: [
              { label: "Daily", description: "Run every day" },
              { label: "Weekly", description: "Run every week" },
            ],
            multiSelect: false,
          },
        ],
      },
    };

  match = userText.match(/call askuserquestion-multi (.*)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__AskUserQuestion",
      input: {
        questions: [
          {
            header: "Regions",
            question: match[1].trim(),
            options: [
              { label: "East, Central", description: "Combined region" },
              { label: "East", description: "East only" },
              { label: 'Quote "this". Done', description: "Quoted label" },
            ],
            multiSelect: true,
          },
        ],
      },
    };

  if (/^call askuserquestion-empty$/im.test(userText))
    return {
      type: "tool_call",
      name: "mcp__cydo__AskUserQuestion",
      input: {
        questions: [
          {
            header: "Empty",
            question: "",
            options: [{ label: "", description: "An empty label" }],
            multiSelect: false,
          },
        ],
      },
    };

  // "call askuserquestion <question>" → MCP AskUserQuestion tool call
  match = userText.match(/call askuserquestion (.*)/is);
  if (match)
    return {
      type: "tool_call",
      name: "mcp__cydo__AskUserQuestion",
      input: {
        questions: [
          {
            header: "Test",
            question: match[1].trim(),
            options: [
              { label: "Yes", description: "Confirm" },
              { label: "No", description: "Deny" },
            ],
            multiSelect: false,
          },
        ],
      },
    };

  // "trigger compaction" — response with inflated totalTokens to exceed compact limit
  if (/trigger compaction/i.test(userText)) {
    return {
      type: "text",
      text: "Ready for compaction.",
      totalTokens: 500_000,
    };
  }

  // "call permissiontool <toolname> <json>" → tool_use for a named tool (triggers permission prompt)
  match = userText.match(/call permissiontool (\S+) (.*)/is);
  if (match)
    return {
      type: "tool_call",
      name: match[1].trim(),
      input: JSON.parse(match[2].trim()),
    };

  // "use builtin view <path>" → Copilot built-in view tool (triggers permission.requested)
  match = userText.match(/use builtin view (\S+)/i);
  if (match)
    return { type: "builtin_tool", name: "view", input: { path: match[1] } };

  // "web search <query>" — trigger a web_search_call response
  match = userText.match(/web search (.+)/i);
  if (match) return { type: "web_search", query: match[1].trim() };

  // Default: echo back
  return { type: "text", text: userText };
}
