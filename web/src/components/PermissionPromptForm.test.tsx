// @vitest-environment jsdom
import { createRef } from "preact";
import { act } from "preact/test-utils";
import { toolInputFields } from "../test-support/toolInputFields";
import { mcpInputCollisions } from "../test-support/mcpInputCollisions";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import { beforeAll, describe, expect, it, vi } from "vitest";
import { configureTreeSitterAssets } from "../lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { renderToString } from "preact-render-to-string";
import { PermissionPromptForm, formatTimeLeft } from "./PermissionPromptForm";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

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

it.each(mcpInputCollisions)(
  "renders example:$name fields generically",
  ({ name, input }) => {
    const root = roots.create();
    roots.render(
      <PermissionPromptForm
        toolName={name}
        tool_server="example"
        driver={name === name.toLowerCase() ? "copilot" : "claude"}
        input={input}
        onAllow={() => {}}
        onDeny={() => {}}
        onCancelTimeout={() => {}}
      />,
      root,
    );
    expect(
      Array.from(
        root.querySelectorAll(".field-label"),
        (label) => label.textContent,
      ),
    ).toEqual(Object.keys(input).map((key) => key + ":"));
    expect(
      root.querySelector(".permission-prompt-tool-details")?.textContent,
    ).toBe("");
  },
);

it.each(toolInputFields)(
  "shows remaining $name inputs",
  ({ name, toolServer, input, field }) => {
    const root = roots.create();
    roots.render(
      <PermissionPromptForm
        toolName={name}
        tool_server={toolServer}
        driver="claude"
        input={input}
        onAllow={() => {}}
        onDeny={() => {}}
        onCancelTimeout={() => {}}
      />,
      root,
    );
    expect(
      Array.from(
        root.querySelectorAll(".tool-input-field"),
        (row) => row.textContent,
      ),
    ).toContain(field);
  },
);

it("shows the MCP server alongside a built-in tool name", () => {
  const root = roots.create();
  roots.render(
    <PermissionPromptForm
      toolName="Bash"
      tool_server="example"
      driver="claude"
      input={{ command: "inspect" }}
      onAllow={() => {}}
      onDeny={() => {}}
      onCancelTimeout={() => {}}
    />,
    root,
  );
  const title = root.querySelector(".permission-prompt-tool");
  expect(title?.querySelector(".tool-server")?.textContent).toBe("example");
  expect(title?.querySelector(".tool-name")?.textContent).toBe("Bash");
});

it("renders an unsandboxed shell prompt with its description, command, cwd, and timeout", async () => {
  const root = roots.create();
  const command = 'printf "%s" "$SHELL"';
  const description =
    "Check the host execution context outside the task sandbox";
  const cwd = "/tmp/cydo-test-workspace";
  roots.render(
    <PermissionPromptForm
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

  await actPoll({
    description: "highlighted shell command",
    ready: () =>
      root.querySelector(".permission-prompt-input pre span[style]") !== null,
  });
  expect(root.textContent).toContain(description);
  expect(
    Array.from(root.querySelectorAll("pre"), (pre) => pre.textContent),
  ).toContain(command);
  expect(root.querySelector(".tool-subtitle-path")?.textContent).toBe(cwd);
  expect(root.textContent).toContain("Timeout: 5 s");
});

it("lets the user cancel the timeout only while the timed prompt accepts input", async () => {
  const root = roots.create();
  const onCancelTimeout = vi.fn();
  const render = (expiresAt?: number, sending = false) => {
    roots.render(
      <PermissionPromptForm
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
  expect(cancelButton()).toBeNull();
  render(deadline, true);
  expect(cancelButton()).toBeNull();
  render(deadline);
  const button = cancelButton();
  expect(button).not.toBeNull();
  await act(() => {
    button!.click();
  });
  expect(onCancelTimeout).toHaveBeenCalledTimes(1);
});

function renderPermissionQuoteForm() {
  const root = roots.create();
  const insertTextRef = createRef<(text: string) => void>();
  const onDeny = vi.fn();
  const render = (sending = false) => {
    roots.render(
      <PermissionPromptForm
        toolName="Bash"
        driver="claude"
        input={{ command: "ls" }}
        sending={sending}
        onAllow={() => {}}
        onDeny={onDeny}
        onCancelTimeout={() => {}}
        insertTextRef={insertTextRef}
      />,
      root,
    );
  };
  render();
  const deny = () =>
    act(() => {
      root.querySelector<HTMLButtonElement>(".permission-deny-btn")!.click();
    });
  return { root, insertTextRef, onDeny, render, deny };
}

it("registers the reason inserter when Deny is opened", async () => {
  const { insertTextRef, deny } = renderPermissionQuoteForm();
  expect(insertTextRef.current).toBeNull();
  await deny();
  expect(insertTextRef.current).toBeTypeOf("function");
});

it("appends the exact quote to the submitted denial reason", async () => {
  const { root, insertTextRef, onDeny, deny } = renderPermissionQuoteForm();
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
  const { insertTextRef, render, deny } = renderPermissionQuoteForm();
  await deny();
  expect(insertTextRef.current).toBeTypeOf("function");
  render(true);
  expect(insertTextRef.current).toBeNull();
});
