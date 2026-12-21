import { describe, expect, it } from "vitest";
import { conversationOutline, outlinePreview } from "./conversationOutline";
import { reduceMessage } from "./sessionReducer";
import { replayInitialState, replayStream } from "./testing/replayStreams";
import type { DisplayMessage } from "./types";

describe("conversation overview", () => {
  const prompt: DisplayMessage = {
    id: "prompt",
    type: "user",
    seq: 1,
    content: [{ type: "text", text: "Question" }],
  };

  const formattedText = "**word** [x](y)  a\nb &amp;";
  const literalPreview = "**word** [x](y) a b &amp;";
  const markdownPreview = "word x a b &";

  it.each<{
    label: string;
    flags: Partial<DisplayMessage>;
    preview: string;
  }>([
    { label: "a human prompt", flags: {}, preview: literalPreview },
    {
      label: "a framed first prompt",
      flags: {
        isSynthetic: true,
        cydoMetas: [
          {
            label: "Session start: agentic",
            bodyVar: "prompt",
            bodyMarkdown: false,
            vars: { prompt: formattedText },
          },
        ],
      },
      preview: literalPreview,
    },
    {
      label: "a synthetic message",
      flags: { isSynthetic: true },
      preview: markdownPreview,
    },
    {
      label: "a framed task prompt",
      flags: {
        isSynthetic: true,
        cydoMetas: [
          {
            label: "Task prompt: parent -> child",
            bodyVar: "prompt",
            bodyMarkdown: true,
            vars: { prompt: formattedText },
          },
        ],
      },
      preview: markdownPreview,
    },
  ])("previews $label using its text format", ({ flags, preview }) => {
    const entries = conversationOutline({
      messages: [
        {
          ...prompt,
          content: [
            {
              type: "text",
              text: flags.cydoMetas ? "Framed message" : formattedText,
            },
          ],
          ...flags,
        },
      ],
      blocks: new Map(),
    });
    expect(entries).toMatchObject([{ kind: "user", preview }]);
  });

  it.each([
    ["steering", { isSteering: true, isSynthetic: true }],
    ["synthetic", { isSynthetic: true }],
  ])("keeps the transcript's %s badge on user entries", (label, flags) => {
    const entries = conversationOutline({
      messages: [{ ...prompt, ...flags }],
      blocks: new Map(),
    });
    expect(entries).toMatchObject([
      { preview: "Question", badge: { class: label, label } },
    ]);
  });

  it.each([false, true])(
    "keeps the native origin badge on a synthetic user entry (steering=%s)",
    (isSteering) => {
      const entries = conversationOutline({
        messages: [
          { ...prompt, isSynthetic: true, isSteering, nativeOrigin: "peer" },
        ],
        blocks: new Map(),
      });
      expect(entries).toMatchObject([
        { preview: "Question", badge: { label: "peer", nativeOrigin: true } },
      ]);
    },
  );

  it("retains the steering badge on a CyDo-styled user entry without an origin", () => {
    const entries = conversationOutline({
      messages: [
        {
          ...prompt,
          isSteering: true,
          cydoMetas: [{ label: "Restart nudge" }],
        },
      ],
      blocks: new Map(),
    });
    expect(entries).toMatchObject([
      {
        cydoLabel: "Restart nudge",
        badge: { class: "steering", label: "steering" },
      },
    ]);
  });

  it("uses the CyDo label separately from the result preview and text badge", () => {
    const entries = conversationOutline({
      messages: [
        {
          ...prompt,
          cydoMetas: [
            {
              label: "Task result",
              bodyVar: "result",
              vars: { result: "Checks passed" },
            },
          ],
        },
      ],
      blocks: new Map(),
    });
    expect(entries).toMatchObject([
      {
        preview: "Checks passed",
        cydoLabel: "Task result",
        cydoLabelIsPreview: false,
      },
    ]);
    expect(entries[0]?.badge).toBeUndefined();
  });

  it("marks the preview as a fallback to the original CyDo label", () => {
    const label = "**Task**   result";
    const entries = conversationOutline({
      messages: [{ ...prompt, cydoMetas: [{ label }] }],
      blocks: new Map(),
    });
    expect(entries).toMatchObject([
      {
        preview: "**Task** result",
        cydoLabel: label,
        cydoLabelIsPreview: true,
      },
    ]);
  });

  it("uses the display order of user and text rows from a replay stream", () => {
    let task = replayInitialState("claude");
    for (const op of replayStream("claude", 1)) {
      if (op.kind !== "event") continue;
      if (op.event.type === "turn/stop") break;
      task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
      if (
        op.event.type === "item/started" &&
        op.event.item_id === "turn-0-item"
      ) {
        expect(conversationOutline(task).slice(-2)).toMatchObject([
          { kind: "user", preview: "Generated text 1015568748", final: false },
          {
            kind: "agent",
            preview: "Generated text 1015568748",
            key: task.itemIdMap.get(op.event.item_id),
            final: true,
          },
        ]);
        return;
      }
    }
    expect.unreachable("The first turn must contain its text item");
  });

  it("omits queued and scoped sidechain rows from the replay stream", () => {
    let task = replayInitialState("claude");
    for (const op of replayStream("claude", 1, { windowed: true })) {
      if (op.kind !== "event") continue;
      task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
      if (op.event.type === "turn/stop" && !op.event.parent_tool_use_id) break;
    }
    const sidechainBlocks = [...task.blocks].filter(
      ([, block]) => block.isSidechain,
    );
    expect(sidechainBlocks.length).toBeGreaterThan(0);
    const outlineKeys = conversationOutline(task).map(({ key }) => key);
    for (const [key] of sidechainBlocks) expect(outlineKeys).not.toContain(key);
    expect(task.messages.some((message) => message.pending)).toBe(true);
    expect(
      conversationOutline(task).map(({ kind, preview }) => [kind, preview]),
    ).toEqual([
      ["user", "replay"],
      ["user", "steering"],
      ["user", "removed"],
      ["user", "queued"],
      ["user", "Generated text 1015568748"],
      ["agent", "Generated text 1015568748 delta"],
    ]);
  });

  it("omits a top-level sidechain block from a visible assistant turn", () => {
    let task = replayInitialState("claude");
    for (const op of replayStream("claude", 1, {
      topLevelSidechain: "block",
    })) {
      if (op.kind !== "event") continue;
      task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
      if (
        op.event.type !== "item/completed" ||
        op.event.item_id !== "top-level-sidechain"
      )
        continue;
      expect(
        conversationOutline(task)
          .filter(({ kind }) => kind === "agent")
          .map(({ preview }) => preview),
      ).toEqual(["Generated text 1015568748 delta"]);
      return;
    }
    expect.unreachable("The replay stream must complete the sidechain block");
  });

  it("hides visible text when late turn metadata marks its turn as sidechain", () => {
    let task = replayInitialState("claude");
    for (const op of replayStream("claude", 1, {
      topLevelSidechain: "turn",
    })) {
      if (op.kind !== "event") continue;
      if (op.event.type === "turn/delta" && op.event.is_sidechain) {
        expect(conversationOutline(task)).toContainEqual(
          expect.objectContaining({
            kind: "agent",
            preview: "Generated text 1015568748 delta",
          }),
        );
        task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
        expect(
          conversationOutline(task).some(({ kind }) => kind === "agent"),
        ).toBe(false);
        return;
      }
      task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
    }
    expect.unreachable("The replay stream must mark the turn as sidechain");
  });

  it("marks the last text entry before the next prompt as final", () => {
    let task = replayInitialState("claude");
    for (const op of replayStream("claude", 1)) {
      if (op.kind !== "event") continue;
      task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
      if (
        op.event.type === "item/started" &&
        op.event.item_id === "turn-0-abandoned"
      ) {
        expect(
          conversationOutline(task)
            .slice(-2)
            .map(({ kind, final }) => [kind, final]),
        ).toEqual([
          ["agent", false],
          ["agent", true],
        ]);
      }
      if (
        op.event.type !== "item/started" ||
        op.event.item_id !== "turn-1-item"
      )
        continue;
      expect(
        conversationOutline(task)
          .slice(-3)
          .map(({ kind, preview, final }) => [kind, preview, final]),
      ).toEqual([
        ["agent", "Generated text 1015568748 delta", true],
        ["user", "Generated text 1586005467", false],
        ["agent", "Generated text 1586005467", true],
      ]);
      return;
    }
    expect.unreachable("The replay stream must start the second turn's text");
  });

  it.each(["claude", "pi", "codex"] as const)(
    "previews questions as %s supplies the tool input",
    (driver) => {
      let task = replayInitialState(driver);
      const snapshots = [];
      for (const op of replayStream(driver, 1, {
        askUserQuestion: "pending",
      })) {
        if (op.kind !== "event") continue;
        if (op.event.type === "turn/stop") break;
        task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
        if (
          !("item_id" in op.event) ||
          op.event.item_id !== "overview-question"
        )
          continue;
        snapshots.push(
          conversationOutline(task)
            .filter(({ questionCount }) => questionCount !== undefined)
            .map(({ preview, questionCount }) => [preview, questionCount]),
        );
      }

      const first = [["Which regions?", 1]];
      const both = [["Which regions?", 2]];
      expect(snapshots).toEqual(
        driver === "codex"
          ? [both, both]
          : [[], first, first, first, first, first, first, both, both, both],
      );
    },
  );

  it.each([
    ["claude", "structured", "East, Central · West · After review"],
    ["codex", "structured", "East, Central · West · After review"],
    ["codex", "legacy", "East, Central, West · Weekly"],
    ["pi", "free-text", "East only"],
    ["codex", "mixed-whitespace", "East · Weekly"],
    ["codex", "whitespace", ""],
    ["claude", "native", "East, Central, West · Weekly"],
    ["claude", "cancelled", null],
    ["claude", "denied", null],
  ] as const)(
    "lists the question and previews its %s %s outcome",
    (driver, outcome, preview) => {
      let task = replayInitialState(driver);
      const lifecycle = [];
      for (const op of replayStream(driver, 1, { askUserQuestion: outcome })) {
        if (op.kind !== "event") continue;
        task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
        if (op.event.type === "turn/stop") {
          lifecycle.push(op.event.type);
          if (driver === "claude") {
            const rows = conversationOutline(task);
            expect(rows.at(-1)).toMatchObject({
              kind: "agent",
              preview: "Which regions?",
              final: true,
            });
          }
        } else if (
          (op.event.type === "item/result" ||
            op.event.type === "item/denied") &&
          op.event.item_id === "overview-question"
        ) {
          lifecycle.push(op.event.type);
        }
      }
      const resolution =
        outcome === "denied" ? ["item/denied", "item/result"] : ["item/result"];
      expect(lifecycle).toEqual(
        driver === "claude"
          ? ["turn/stop", ...resolution]
          : [...resolution, "turn/stop"],
      );

      const rows = conversationOutline(task);
      const questionIndex = rows.findIndex(
        (entry) => entry.questionCount !== undefined,
      );
      const question = rows[questionIndex]!;
      expect(
        task.messages.find(({ id }) => id === question.messageKey)?.streaming,
      ).toBe(false);
      expect(rows[questionIndex - 1]).toMatchObject({
        kind: "agent",
        preview: "Generated text 1015568748 delta",
        final: false,
      });
      expect(question).toMatchObject({
        kind: "agent",
        questionCount: outcome === "free-text" ? 1 : 2,
        preview: "Which regions?",
        final: true,
      });
      expect(question.blockKey).toBe(task.itemIdMap.get("overview-question"));
      expect(rows.slice(questionIndex + 1)).toMatchObject(
        preview === null
          ? []
          : [
              {
                kind: "user",
                preview,
                final: false,
                messageKey: question.messageKey,
                blockKey: question.blockKey,
              },
            ],
      );
    },
  );

  it.each([
    ["after selected answers", ["East", "West"], "East · West · Ping me"],
    ["on its own", [], "Ping me"],
  ] as const)(
    "previews a submitted comment %s",
    (_label, selected, preview) => {
      let task = replayInitialState("codex");
      for (const op of replayStream("codex", 1, {
        askUserQuestion: "structured",
      })) {
        if (op.kind !== "event") continue;
        task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
      }

      const key = task.itemIdMap.get("overview-question")!;
      const block = task.blocks.get(key)!;
      const result = {
        answers: [
          { question: "Which regions?", selectedOptions: [...selected] },
          { question: "Which schedule?", selectedOptions: [] },
        ],
        comment: "Ping me",
      };
      const blocks = new Map(task.blocks);
      blocks.set(key, {
        ...block,
        ask: { questions: block.ask?.questions, ...result },
      });

      expect(
        conversationOutline({ ...task, blocks }).filter(
          ({ blockKey, kind }) => blockKey === key && kind === "user",
        ),
      ).toMatchObject([{ preview }]);
    },
  );

  it.each([
    ["free-text", { customText: formattedText }],
    ["legacy joined", { joined: formattedText }],
  ] as const)(
    "preserves a %s answer and comment literally",
    (_label, answer) => {
      let task = replayInitialState("codex");
      for (const op of replayStream("codex", 1, {
        askUserQuestion: "structured",
      })) {
        if (op.kind !== "event") continue;
        task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
      }

      const key = task.itemIdMap.get("overview-question")!;
      const block = task.blocks.get(key)!;
      const blocks = new Map(task.blocks);
      blocks.set(key, {
        ...block,
        ask: {
          questions: block.ask?.questions,
          answers: [{ question: "Which regions?", ...answer }],
          comment: "See [notes](url)  &amp;\n**later**",
        },
      });

      expect(
        conversationOutline({ ...task, blocks }).filter(
          ({ originKind }) => originKind === "answer",
        ),
      ).toMatchObject([
        { preview: `${literalPreview} · See [notes](url) &amp; **later**` },
      ]);
    },
  );

  it("collapses whitespace and truncates by Unicode code point", () => {
    const text = "🙂".repeat(76);
    expect(outlinePreview(`\uFEFF a\t\nb \u00a0${text}界`)).toBe(`a b ${text}`);
  });
});
