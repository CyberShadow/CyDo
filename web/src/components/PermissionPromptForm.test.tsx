// @vitest-environment jsdom
import { createRef, type ComponentProps } from "preact";
import { useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { warmHighlighting } from "../test-support/highlightWarmup";
import { actPoll, ownedRoots, stepAfterReady } from "../test-support/preactAct";
import { beforeAll, describe, expect, it, vi } from "vitest";
import type { PermissionPromptDraft } from "../protocol";
import styles from "../styles.css?raw";
import { configureTreeSitterAssets } from "../lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { renderToString } from "preact-render-to-string";
import { PermissionPromptForm } from "./PermissionPromptForm";
import { formatTimeLeft } from "./PromptCountdown";
import { ToolCall } from "./ToolCall";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

warmHighlighting("bash");

const emptyDraft = { reasonOpen: false, reason: "" };
const claudeOptions = {
  allowForSession: false,
  denyReason: true,
  onAllowForSession: () => {},
};
const draftProps = {
  ...claudeOptions,
  draft: emptyDraft,
  onDraftEdit: () => {},
  onDraftSave: () => {},
};

describe("PermissionPromptForm", () => {
  it("formats the time left before the prompt is denied", () => {
    expect(formatTimeLeft(120_000, 0)).toBe("2:00");
    expect(formatTimeLeft(120_000, 13_500)).toBe("1:47");
    expect(formatTimeLeft(120_000, 119_999)).toBe("0:01");
    expect(formatTimeLeft(120_000, 125_000)).toBe("0:00");
  });

  it("shows the countdown only when the prompt has a deadline", () => {
    const render = (expiresAt?: number) =>
      renderToString(
        <PermissionPromptForm
          {...draftProps}
          toolName="Bash"
          driver="claude"
          input={{ command: "ls" }}
          expiresAt={expiresAt}
          onAllow={() => {}}
          onDeny={() => {}}
          onCancelTimeout={() => {}}
        />,
      );
    expect(render(Date.now() + 60_000)).toContain("Denied automatically in");
    expect(render()).not.toContain("permission-prompt-timeout");
  });
});

const roots = ownedRoots();

it("preserves line breaks in the permission prompt reason", () => {
  const root = roots.create();
  const reason = "This command needs approval.\n\nReview the output path.";
  roots.render(
    <>
      <style>{styles.replace(/^@import .*;$/gm, "")}</style>
      <PermissionPromptForm
        {...draftProps}
        toolName="Read"
        driver="claude"
        input={{ file_path: "/sample/read.txt" }}
        reason={reason}
        onAllow={() => {}}
        onDeny={() => {}}
        onCancelTimeout={() => {}}
      />
    </>,
    root,
  );

  const displayed = root.querySelector(".permission-prompt-reason")!;
  expect(displayed.textContent).toBe(reason);
  expect(getComputedStyle(displayed).whiteSpace).toBe("pre-wrap");
});

it("omits the input band when the subtitle shows all arguments", () => {
  const root = roots.create();
  roots.render(
    <PermissionPromptForm
      {...draftProps}
      toolName="Read"
      driver="claude"
      input={{ file_path: "/sample/read.txt" }}
      onAllow={() => {}}
      onDeny={() => {}}
      onCancelTimeout={() => {}}
    />,
    root,
  );
  expect(
    root.querySelector(".permission-prompt-tool-details")?.textContent.trim(),
  ).toBe("/sample/read.txt");
  expect(root.querySelector(".permission-prompt-input")).toBeNull();
});

it("renders an example:Read prompt generically and identifies the MCP server", () => {
  const root = roots.create();
  roots.render(
    <PermissionPromptForm
      {...draftProps}
      toolName="Read"
      tool_server="example"
      driver="claude"
      input={{ file_path: "/sample/read.txt", limit: 5 }}
      onAllow={() => {}}
      onDeny={() => {}}
      onCancelTimeout={() => {}}
    />,
    root,
  );
  const title = root.querySelector(".permission-prompt-tool");
  expect(title?.querySelector(".tool-server")?.textContent).toBe("example");
  expect(title?.querySelector(".tool-name")?.textContent).toBe("Read");
  expect(
    root.querySelector(".permission-prompt-tool-details")?.textContent,
  ).toBe("");
  expect(
    Array.from(
      root.querySelectorAll(".permission-prompt-input .tool-input-field"),
      (row) => row.textContent,
    ),
  ).toEqual(["file_path: /sample/read.txt", "limit: 5"]);
});

it("shows the Claude Read path in the prompt details and the extra field in the body", () => {
  const root = roots.create();
  roots.render(
    <PermissionPromptForm
      {...draftProps}
      toolName="Read"
      driver="claude"
      input={{ file_path: "/sample/read.txt", extra: "sample value" }}
      onAllow={() => {}}
      onDeny={() => {}}
      onCancelTimeout={() => {}}
    />,
    root,
  );
  expect(
    root.querySelector(".permission-prompt-tool-details .tool-subtitle-path")
      ?.textContent,
  ).toBe("/sample/read.txt");
  expect(
    root.querySelector(".permission-prompt-input .tool-input-field")
      ?.textContent,
  ).toBe("extra: sample value");
});

it("shows the same pending CreateTask subtitle in the prompt and transcript", () => {
  const root = roots.create();
  const input = {
    title: "Review the build",
    entry_point: "agentic",
    start: false,
    prompt: "Inspect the build output",
  };
  roots.render(
    <PermissionPromptForm
      {...draftProps}
      toolName="CreateTask"
      tool_server="cydo"
      driver="claude"
      input={input}
      onAllow={() => {}}
      onDeny={() => {}}
      onCancelTimeout={() => {}}
    />,
    root,
  );
  const transcript = roots.create();
  roots.render(
    <ToolCall
      name="CreateTask"
      toolServer="cydo"
      driver="claude"
      input={input}
    />,
    transcript,
  );

  const details = root.querySelector(".permission-prompt-tool-details");
  expect(details?.textContent).toContain(input.title);
  expect(
    Array.from(
      details!.querySelectorAll(".tool-subtitle-tag"),
      (tag) => tag.textContent,
    ),
  ).toEqual(["agentic", "draft"]);
  expect(details?.textContent).toBe(
    transcript.querySelector(".tool-header .tool-subtitle")?.textContent,
  );
  const body = root.querySelector(".permission-prompt-input");
  expect(body?.textContent).toContain(input.prompt);
  expect(body?.querySelectorAll(".tool-input-field")).toHaveLength(0);
});

it("renders an unsandboxed shell prompt with its description, command, cwd, and timeout", async () => {
  const root = roots.create();
  const command = 'printf "%s" "$SHELL"';
  const description =
    "Check the host execution context outside the task sandbox";
  const cwd = "/tmp/cydo-test-workspace";
  roots.render(
    <PermissionPromptForm
      {...draftProps}
      toolName="UnsandboxedCommand"
      tool_server="cydo"
      driver="claude"
      input={{ command, description, cwd, timeout: 5 }}
      onAllow={() => {}}
      onDeny={() => {}}
      onCancelTimeout={() => {}}
    />,
    root,
  );

  await finishShellInput(root);
  expect(root.textContent).toContain(description);
  expect(
    Array.from(root.querySelectorAll("pre"), (pre) => pre.textContent),
  ).toContain(command);
  expect(
    root.querySelector(".permission-prompt-tool-details .tool-subtitle-path"),
  ).toBeNull();
  expect(
    root.querySelector(".tool-input-field .tool-subtitle-path")?.textContent,
  ).toBe(cwd);
  expect(root.textContent).toContain("5s");
});

function finishShellInput(root: HTMLElement) {
  return actPoll(
    stepAfterReady({
      description: "structured and highlighted shell input",
      ready: () =>
        root.querySelector(
          '[data-testid="source-tree-input"] pre span[style*="color"]',
        ) !== null,
    }),
  );
}

it("lets the user cancel the timeout only while the timed prompt accepts input", async () => {
  const root = roots.create();
  const onCancelTimeout = vi.fn();
  const render = (
    expiresAt?: number,
    sending?: ComponentProps<typeof PermissionPromptForm>["sending"],
  ) => {
    roots.render(
      <PermissionPromptForm
        {...draftProps}
        toolName="Bash"
        driver="claude"
        input={{ command: "ls" }}
        expiresAt={expiresAt}
        sending={sending}
        onAllow={() => {}}
        onDeny={() => {}}
        onCancelTimeout={onCancelTimeout}
      />,
      root,
    );
  };
  const cancelButton = () =>
    root.querySelector<HTMLButtonElement>(
      'button[aria-label="Cancel the automatic denial and wait for your answer"]',
    );
  const deadline = Date.now() + 60_000;
  render();
  await finishShellInput(root);
  expect(cancelButton()).toBeNull();
  render(deadline, "allow");
  expect(cancelButton()?.disabled).toBe(true);
  render(deadline);
  const button = cancelButton();
  expect(button).not.toBeNull();
  await act(() => {
    button!.click();
  });
  expect(onCancelTimeout).toHaveBeenCalledTimes(1);
});

function renderPermissionDraftForm(
  props: Pick<
    Partial<ComponentProps<typeof PermissionPromptForm>>,
    "draft" | "expiresAt" | "sending" | "allowForSession" | "denyReason"
  > = {},
) {
  const root = roots.create();
  const insertTextRef = createRef<(text: string) => void>();
  const onDeny = vi.fn();
  const onAllowForSession = vi.fn();
  const onDraftSave = vi.fn<(draft: PermissionPromptDraft) => void>();
  const onCancelTimeout = vi.fn();

  function Form({
    sending,
    expiresAt,
    snapshot,
  }: {
    sending?: ComponentProps<typeof PermissionPromptForm>["sending"];
    expiresAt?: number;
    snapshot?: PermissionPromptDraft;
  }) {
    const [draft, setDraft] = useState(props.draft ?? emptyDraft);
    return (
      <PermissionPromptForm
        toolName="Read"
        driver="claude"
        input={{ file_path: "/sample/read.txt" }}
        onAllow={() => {}}
        allowForSession={props.allowForSession ?? false}
        denyReason={props.denyReason ?? true}
        onAllowForSession={onAllowForSession}
        onDeny={onDeny}
        onCancelTimeout={onCancelTimeout}
        onDraftSave={onDraftSave}
        insertTextRef={insertTextRef}
        expiresAt={expiresAt}
        draft={snapshot ?? draft}
        onDraftEdit={setDraft}
        sending={sending}
      />
    );
  }

  const render = (
    sending?: ComponentProps<typeof PermissionPromptForm>["sending"],
    overrides: { expiresAt?: number; snapshot?: PermissionPromptDraft } = {
      expiresAt: props.expiresAt,
    },
  ) => {
    roots.render(<Form sending={sending} {...overrides} />, root);
  };
  render(props.sending);
  const deny = () =>
    act(() => {
      root.querySelector<HTMLButtonElement>(".permission-deny-btn")!.click();
    });
  const typeReason = (reason: string) =>
    act(() => {
      const textarea = root.querySelector("textarea")!;
      textarea.value = reason;
      textarea.dispatchEvent(new Event("input", { bubbles: true }));
    });
  return {
    root,
    insertTextRef,
    onDeny,
    onAllowForSession,
    onDraftSave,
    onCancelTimeout,
    render,
    deny,
    typeReason,
  };
}

it("denies immediately without a reason editor when reasons are disabled", async () => {
  const { root, deny, onDeny, onDraftSave } = renderPermissionDraftForm({
    denyReason: false,
  });

  await deny();

  expect(onDeny).toHaveBeenCalledExactlyOnceWith();
  expect(root.querySelector("textarea")).toBeNull();
  expect(onDraftSave).not.toHaveBeenCalled();
});

it("submits a session approval when the prompt offers it", async () => {
  const { root, onAllowForSession } = renderPermissionDraftForm({
    allowForSession: true,
    denyReason: false,
  });
  const button = [...root.querySelectorAll("button")].find(
    (button) => button.textContent.trim() === "Allow for session",
  );
  expect(button).toBeDefined();

  await act(() => {
    button!.click();
  });

  expect(onAllowForSession).toHaveBeenCalledExactlyOnceWith();
});

it("registers the reason inserter when Deny is opened", async () => {
  const { root, insertTextRef, deny, onDeny } = renderPermissionDraftForm();
  expect(root.textContent).not.toContain("Allow for session");
  expect(insertTextRef.current).toBeNull();
  await deny();
  expect(insertTextRef.current).toBeTypeOf("function");
  expect(onDeny).not.toHaveBeenCalled();
});

it("appends the exact quote to the submitted denial reason", async () => {
  const { root, insertTextRef, onDeny, deny } = renderPermissionDraftForm();
  await deny();
  const reason = root.querySelector("textarea")!;
  await act(() => {
    reason.value = "Existing reason  ";
    reason.dispatchEvent(new Event("input", { bubbles: true }));
    reason.setSelectionRange(0, 8);
  });

  await act(() => {
    insertTextRef.current!("> quote\n\n");
  });
  expect(reason.value).toBe("Existing reason\n\n> quote\n\n");
  await deny();
  expect(onDeny).toHaveBeenCalledWith("Existing reason\n\n> quote\n\n");
});

it("unregisters the reason inserter while sending", async () => {
  const { insertTextRef, render, deny } = renderPermissionDraftForm();
  await deny();
  expect(insertTextRef.current).toBeTypeOf("function");
  render("deny");
  expect(insertTextRef.current).toBeNull();
});

it("immediately saves and focuses the reason box when Deny opens it", async () => {
  const { root, deny, onDraftSave } = renderPermissionDraftForm();
  expect(root.querySelector("textarea")).toBeNull();

  await deny();

  expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({
    reasonOpen: true,
    reason: "",
  });
  expect(root.querySelector("textarea")).toBe(document.activeElement);
});

it("debounces denial reason edits into one save", async () => {
  vi.useFakeTimers();
  try {
    const { typeReason, onDraftSave } = renderPermissionDraftForm({
      draft: { reasonOpen: true, reason: "" },
    });
    await typeReason("Review");
    vi.advanceTimersByTime(300);
    await typeReason("Review the path");
    vi.advanceTimersByTime(499);
    expect(onDraftSave).not.toHaveBeenCalled();

    vi.advanceTimersByTime(1);
    expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({
      reasonOpen: true,
      reason: "Review the path",
    });
  } finally {
    vi.useRealTimers();
  }
});

it("cancels the queued reason save when a snapshot replaces the displayed draft", async () => {
  vi.useFakeTimers();
  try {
    const { typeReason, render, root, onDraftSave } = renderPermissionDraftForm(
      {
        draft: { reasonOpen: true, reason: "" },
      },
    );
    await typeReason("Superseded");
    expect(root.querySelector("textarea")?.value).toBe("Superseded");

    render(undefined, { snapshot: { reasonOpen: true, reason: "Restored" } });

    expect(root.querySelector("textarea")?.value).toBe("Restored");
    await act(() => {
      vi.advanceTimersByTime(500);
    });
    expect(onDraftSave).not.toHaveBeenCalled();
  } finally {
    vi.useRealTimers();
  }
});

it("keeps the editor tab's pending text when another tab cancels the timeout", async () => {
  vi.useFakeTimers();
  try {
    const props = {
      draft: { reasonOpen: true, reason: "" },
      expiresAt: Date.now() + 60_000,
    };
    const editor = renderPermissionDraftForm(props);
    const other = renderPermissionDraftForm(props);
    other.onCancelTimeout.mockImplementation(() => {
      // The cancellation notification changes only the deadline in each tab.
      editor.render(undefined, {});
      other.render(undefined, {});
    });

    await editor.typeReason("Review the path");
    await act(() => {
      other.root
        .querySelector<HTMLButtonElement>(
          '[aria-label="Cancel the automatic denial and wait for your answer"]',
        )!
        .click();
    });

    expect(other.onCancelTimeout).toHaveBeenCalledTimes(1);
    expect(editor.root.querySelector(".permission-prompt-timeout")).toBeNull();
    expect(editor.root.querySelector("textarea")?.value).toBe(
      "Review the path",
    );
    expect(editor.onDraftSave).not.toHaveBeenCalled();

    await act(() => {
      vi.advanceTimersByTime(500);
    });
    expect(editor.onDraftSave).toHaveBeenCalledExactlyOnceWith({
      reasonOpen: true,
      reason: "Review the path",
    });
    expect(other.onDraftSave).not.toHaveBeenCalled();
  } finally {
    vi.useRealTimers();
  }
});

it("submits the denial reason and cancels its pending save", async () => {
  vi.useFakeTimers();
  try {
    const { deny, onDeny, onDraftSave, typeReason } = renderPermissionDraftForm(
      {
        draft: { reasonOpen: true, reason: "" },
      },
    );
    await typeReason("Review the path");
    await deny();
    expect(onDeny).toHaveBeenCalledExactlyOnceWith("Review the path");

    vi.advanceTimersByTime(500);
    expect(onDraftSave).not.toHaveBeenCalled();
  } finally {
    vi.useRealTimers();
  }
});

it("shows a restored denial reason without taking focus", () => {
  const focusRoot = roots.create();
  roots.render(<button type="button">Keep focus</button>, focusRoot);
  const button = focusRoot.querySelector("button")!;
  button.focus();

  const { root } = renderPermissionDraftForm({
    draft: { reasonOpen: true, reason: "Review the path" },
  });

  expect(root.querySelector("textarea")?.value).toBe("Review the path");
  expect(document.activeElement).toBe(button);
});

it("keeps the submitted denial reason visible and disabled while sending", () => {
  const { root } = renderPermissionDraftForm({
    draft: { reasonOpen: true, reason: "Review the path" },
    sending: "deny",
  });

  const reason = root.querySelector("textarea")!;
  expect(reason.value).toBe("Review the path");
  expect(reason.disabled).toBe(true);
  const deny = root.querySelector<HTMLButtonElement>(".permission-deny-btn")!;
  expect(deny.textContent).toBe("Sending…");
  expect(deny.disabled).toBe(true);
});
