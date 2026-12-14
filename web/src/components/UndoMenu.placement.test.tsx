// @vitest-environment jsdom

import { useRef, useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import { OverlayProvider } from "../overlay";
import { ownedRoots } from "../test-support/preactAct";
import { UndoMenu } from "./UndoMenu";

const roots = ownedRoots();

it("keeps outside focus when the Undo action row is initially clipped", async () => {
  function Fixture() {
    const buttonRef = useRef<HTMLButtonElement>(null);
    const [open, setOpen] = useState(false);
    return (
      <>
        <button
          data-outside
          onClick={() => {
            setOpen(true);
          }}
        >
          Outside
        </button>
        <div class="message-list">
          <div
            ref={(row) => {
              if (row)
                row.getBoundingClientRect = () => new DOMRect(0, -30, 30, 22);
            }}
          >
            <button
              ref={(button) => {
                buttonRef.current = button;
                if (button) button.scrollIntoView = vi.fn();
              }}
            >
              Undo
            </button>
            {open && (
              <UndoMenu
                pending={{
                  kind: "requesting",
                  requestId: "undo-preview-1",
                  anchor: "boundary-7",
                  retainsPrompt: false,
                }}
                buttonRef={buttonRef}
                onSelect={vi.fn()}
                onDismiss={() => {
                  setOpen(false);
                }}
                onRefresh={vi.fn()}
              />
            )}
          </div>
        </div>
      </>
    );
  }
  const root = roots.create();
  roots.render(
    <OverlayProvider>
      <Fixture />
    </OverlayProvider>,
    root,
  );
  const outside = root.querySelector<HTMLButtonElement>("[data-outside]")!;
  outside.focus();

  await act(() => {
    outside.click();
  });

  expect(root.querySelector('[role="menu"]')).toBeNull();
  expect(document.activeElement).toBe(outside);
});
