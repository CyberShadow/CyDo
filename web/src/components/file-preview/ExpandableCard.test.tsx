// @vitest-environment jsdom
import { render } from "preact";
import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ExpandableCard } from "./ExpandableCard";

describe("ExpandableCard", () => {
  let container: HTMLDivElement;
  const preview = "Preview contents";

  beforeEach(() => {
    container = document.createElement("div");
    document.body.appendChild(container);
  });

  afterEach(async () => {
    window.getSelection()!.removeAllRanges();
    await act(() => {
      render(null, container);
    });
    container.remove();
  });

  function expectExpanded(expanded: boolean) {
    const action = expanded ? "Collapse" : "Expand";
    const toggle = container.querySelector<HTMLButtonElement>(
      `button[aria-label="${action} README.md"]`,
    );
    expect(toggle?.getAttribute("aria-expanded")).toBe(String(expanded));
    if (expanded) {
      expect(container.textContent).toContain(preview);
    } else {
      expect(container.textContent).not.toContain(preview);
    }
    return toggle!;
  }

  it("expands and collapses when the row label is clicked with a collapsed selection", async () => {
    await act(() => {
      render(
        <ExpandableCard
          description="README.md"
          label={<span id="row-label">README.md</span>}
        >
          {preview}
        </ExpandableCard>,
        container,
      );
    });
    const label = container.querySelector<HTMLElement>("#row-label")!;
    const selection = window.getSelection()!;
    selection.collapse(label.firstChild, 0);
    expect(selection.anchorNode).toBe(label.firstChild);
    expect(selection.isCollapsed).toBe(true);

    expectExpanded(false);
    await act(() => {
      label.click();
    });
    expectExpanded(true);
    await act(() => {
      label.click();
    });
    expectExpanded(false);
  });

  it("keeps the preview open when the row label is clicked with text selected", async () => {
    await act(() => {
      render(
        <ExpandableCard
          description="README.md"
          label={<span id="row-label">README.md</span>}
        >
          {preview}
        </ExpandableCard>,
        container,
      );
    });
    const label = container.querySelector<HTMLElement>("#row-label")!;
    const expand = expectExpanded(false);
    await act(() => {
      expand.click();
    });
    expectExpanded(true);

    const selection = window.getSelection()!;
    selection.selectAllChildren(label);
    expect(selection.toString()).toBe("README.md");
    await act(() => {
      label.click();
    });
    expectExpanded(true);
  });

  it("keeps a keyboard-focusable toggle button that expands and collapses", async () => {
    await act(() => {
      render(
        <ExpandableCard
          description="README.md"
          label={<span id="row-label">README.md</span>}
        >
          {preview}
        </ExpandableCard>,
        container,
      );
    });

    const expand = expectExpanded(false);
    expect(expand.tabIndex).toBe(0);
    expand.focus();
    expect(document.activeElement).toBe(expand);

    // jsdom does not synthesize the native button click from Enter or Space.
    await act(() => {
      expand.click();
    });
    const collapse = expectExpanded(true);
    const selection = window.getSelection()!;
    const label = container.querySelector<HTMLElement>("#row-label")!;
    selection.selectAllChildren(label);
    expect(selection.toString()).toBe("README.md");
    await act(() => {
      collapse.click();
    });
    expectExpanded(false);
  });

  it.each(["button", "link"] as const)(
    "runs the inner %s action without expanding or collapsing the row",
    async (control) => {
      const action = vi.fn();
      const content = <span id="inner-action">Open README.md</span>;
      await act(() => {
        render(
          <ExpandableCard
            description="README.md"
            label="README.md"
            controls={
              control === "button" ? (
                <button type="button" onClick={action}>
                  {content}
                </button>
              ) : (
                <a href="#readme" onClick={action}>
                  {content}
                </a>
              )
            }
          >
            {preview}
          </ExpandableCard>,
          container,
        );
      });
      const innerContent =
        container.querySelector<HTMLElement>("#inner-action")!;

      expectExpanded(false);
      await act(() => {
        innerContent.click();
      });
      expect(action).toHaveBeenCalledTimes(1);

      const expand = expectExpanded(false);
      await act(() => {
        expand.click();
      });
      expectExpanded(true);
      await act(() => {
        innerContent.click();
      });
      expect(action).toHaveBeenCalledTimes(2);
      expectExpanded(true);
    },
  );
});
