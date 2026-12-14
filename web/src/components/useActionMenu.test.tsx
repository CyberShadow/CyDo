// @vitest-environment jsdom

import { useRef, useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import { Modal, OverlayProvider } from "../overlay";
import { ownedRoots } from "../test-support/preactAct";
import { useActionMenu } from "./useActionMenu";

const roots = ownedRoots();

function Fixture({ onDismiss }: { onDismiss: () => void }) {
  const buttonRef = useRef<HTMLButtonElement>(null);
  const menuRef = useRef<HTMLDivElement>(null);
  const overlayRef = useActionMenu({ buttonRef, menuRef, onDismiss });
  return (
    <>
      <button ref={buttonRef} data-trigger>
        <span>Actions</span>
      </button>
      <div role="menu" tabIndex={-1} ref={menuRef}>
        <button role="menuitem" ref={overlayRef}>
          Item
        </button>
      </div>
    </>
  );
}

function setup(modal = false) {
  const root = roots.create();
  const onDismiss = vi.fn();
  const onKeyDown = vi.fn();
  roots.render(
    <OverlayProvider>
      <div onKeyDown={onKeyDown}>
        <Fixture onDismiss={onDismiss} />
        <button
          data-outside
          onClick={(event) => {
            event.stopPropagation();
          }}
        >
          Outside
        </button>
      </div>
      {modal && (
        <Modal class="test-modal" aria-label="Confirmation" onClose={vi.fn()}>
          <button autofocus>Confirm</button>
        </Modal>
      )}
    </OverlayProvider>,
    root,
  );
  return { root, onDismiss, onKeyDown };
}

it("focuses the menu on open and restores trigger focus on Escape without propagating", async () => {
  const { root, onDismiss, onKeyDown } = setup();
  const menu = root.querySelector('[role="menu"]')!;
  expect(document.activeElement).toBe(menu);

  await act(() => {
    menu.dispatchEvent(
      new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
    );
  });

  expect(onDismiss).toHaveBeenCalledOnce();
  expect(document.activeElement).toBe(root.querySelector("[data-trigger]"));
  expect(onKeyDown).not.toHaveBeenCalled();
});

it.each([
  ["[data-outside]", 1],
  ["[data-trigger] span", 0],
  ['[role="menuitem"]', 0],
] as const)(
  "dismisses only for outside clicks (%s)",
  async (selector, calls) => {
    const { root, onDismiss } = setup();

    await act(() => {
      root.querySelector<HTMLElement>(selector)!.click();
    });

    expect(onDismiss).toHaveBeenCalledTimes(calls);
  },
);

it("ignores an outside click while a modal is open", async () => {
  const { root, onDismiss } = setup(true);

  await act(() => {
    root.querySelector<HTMLButtonElement>("dialog button")!.click();
  });

  expect(onDismiss).not.toHaveBeenCalled();
});

it("owns a held Escape through keyup after the menu unmounts", async () => {
  const root = roots.create();
  const underneath = vi.fn();
  function Menus() {
    const [open, setOpen] = useState(true);
    return (
      <div onKeyDown={underneath} onKeyUp={underneath}>
        {open && (
          <Fixture
            onDismiss={() => {
              setOpen(false);
            }}
          />
        )}
        <button data-underneath>Underlying control</button>
      </div>
    );
  }
  roots.render(
    <OverlayProvider>
      <Menus />
    </OverlayProvider>,
    root,
  );
  const target = () => root.querySelector("[data-underneath]")!;
  function send(element: Element, type: string, repeat = false) {
    element.dispatchEvent(
      new KeyboardEvent(type, { key: "Escape", bubbles: true, repeat }),
    );
  }

  await act(() => {
    send(root.querySelector('[role="menu"]')!, "keydown");
  });
  expect(root.querySelector('[role="menu"]')).toBeNull();

  send(target(), "keydown", true);
  send(target(), "keyup");
  expect(underneath).not.toHaveBeenCalled();

  send(target(), "keydown");
  expect(underneath).toHaveBeenCalledOnce();
});
