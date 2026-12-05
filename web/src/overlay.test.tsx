/** @vitest-environment jsdom */

import { useLayoutEffect } from "preact/hooks";
import { expect, it, onTestFinished, vi } from "vitest";
import {
  Modal,
  OverlayProvider,
  useModalOpen,
  useOverlay,
  useOverlayOpen,
} from "./overlay";
import { ownedRoots } from "./test-support/preactAct";

const roots = ownedRoots();

function RegisteredOverlay() {
  const ref = useOverlay();
  return <div ref={ref} />;
}

it("reports an open overlay until the last registered element unmounts", () => {
  const root = roots.create();
  let openDuringLayout: boolean | undefined;

  function Status() {
    const { overlayOpen, isOverlayOpen } = useOverlayOpen();
    useLayoutEffect(() => {
      // Capture the first layout read before the provider state update renders.
      openDuringLayout ??= isOverlayOpen();
    }, [isOverlayOpen]);
    return (
      <output>
        {String(overlayOpen)}:{String(isOverlayOpen())}
      </output>
    );
  }

  function renderOverlays(first: boolean, second: boolean) {
    roots.render(
      <OverlayProvider>
        <Status />
        {first && <RegisteredOverlay key="first" />}
        {second && <RegisteredOverlay key="second" />}
      </OverlayProvider>,
      root,
    );
    return root.querySelector("output")?.textContent;
  }

  expect(renderOverlays(true, false)).toBe("true:true");
  expect(openDuringLayout).toBe(true);
  expect(renderOverlays(true, true)).toBe("true:true");
  expect(renderOverlays(false, true)).toBe("true:true");
  expect(renderOverlays(false, false)).toBe("false:false");
});

function TestModal({ label, onClose }: { label: string; onClose: () => void }) {
  return (
    <Modal class="test-modal" aria-label={label} onClose={onClose}>
      <button autofocus>{label}</button>
    </Modal>
  );
}

function escape(target: EventTarget, repeat = false) {
  const event = new KeyboardEvent("keydown", {
    key: "Escape",
    repeat,
    bubbles: true,
    cancelable: true,
  });
  target.dispatchEvent(event);
  return event;
}

function watchDocumentKeydown() {
  const listener = vi.fn();
  document.addEventListener("keydown", listener);
  onTestFinished(() => {
    document.removeEventListener("keydown", listener);
  });
  return listener;
}

it("opens a modal and closes it before removal, restoring focus", ({
  onTestFinished,
}) => {
  const root = roots.create();
  const previous = roots.create().appendChild(document.createElement("button"));
  previous.focus();
  const showModal = vi.spyOn(HTMLDialogElement.prototype, "showModal");
  onTestFinished(() => {
    showModal.mockRestore();
  });

  function Status() {
    const { isOverlayOpen } = useOverlayOpen();
    const isModalOpen = useModalOpen();
    return (
      <output>
        {String(isOverlayOpen())}:{String(isModalOpen())}
      </output>
    );
  }

  const renderModal = (open: boolean) => {
    roots.render(
      <OverlayProvider>
        <Status />
        {open && <TestModal label="Example" onClose={vi.fn()} />}
      </OverlayProvider>,
      root,
    );
  };

  renderModal(true);
  const dialog = root.querySelector("dialog")!;
  expect(dialog.open).toBe(true);
  expect(showModal).toHaveBeenCalledOnce();
  expect(showModal.mock.contexts[0]).toBe(dialog);
  expect(document.activeElement).toBe(dialog.querySelector("button"));
  expect(root.querySelector("output")?.textContent).toBe("true:true");

  const closeDialog = dialog.close.bind(dialog);
  const close = vi.spyOn(dialog, "close").mockImplementation(() => {
    expect(dialog.isConnected).toBe(true);
    closeDialog();
    expect(dialog.open).toBe(false);
  });

  renderModal(false);
  expect(close).toHaveBeenCalledOnce();
  expect(document.activeElement).toBe(previous);
  expect(root.querySelector("output")?.textContent).toBe("false:false");
});

it("uses the latest close callback without reopening the modal", ({
  onTestFinished,
}) => {
  const root = roots.create();
  const showModal = vi.spyOn(HTMLDialogElement.prototype, "showModal");
  const close = vi.spyOn(HTMLDialogElement.prototype, "close");
  onTestFinished(() => {
    showModal.mockRestore();
    close.mockRestore();
  });
  const first = vi.fn();
  const latest = vi.fn();
  const renderModal = (onClose: () => void) => {
    roots.render(
      <OverlayProvider>
        <TestModal label="Example" onClose={onClose} />
      </OverlayProvider>,
      root,
    );
  };

  renderModal(first);
  renderModal(latest);
  expect(showModal).toHaveBeenCalledOnce();
  expect(close).not.toHaveBeenCalled();

  escape(root.querySelector("dialog button")!);
  expect(first).not.toHaveBeenCalled();
  expect(latest).toHaveBeenCalledOnce();
});

it.each(["body", "dialog"])(
  "consumes Escape from the %s before it reaches document listeners",
  (target) => {
    const root = roots.create();
    const onClose = vi.fn();
    roots.render(
      <OverlayProvider>
        <TestModal label="Example" onClose={onClose} />
      </OverlayProvider>,
      root,
    );
    const listener = watchDocumentKeydown();
    const dialog = root.querySelector("dialog")!;
    dialog.querySelector("button")!.blur();
    expect(document.activeElement).toBe(document.body);

    const event = escape(target === "body" ? document.body : dialog);
    expect(event.defaultPrevented).toBe(true);
    expect(onClose).toHaveBeenCalledOnce();
    expect(listener).not.toHaveBeenCalled();
  },
);

it("lets Escape reach document listeners when no modal is open", () => {
  roots.render(<OverlayProvider>{null}</OverlayProvider>, roots.create());
  const listener = watchDocumentKeydown();

  const event = escape(document.body);
  expect(event.defaultPrevented).toBe(false);
  expect(listener).toHaveBeenCalledExactlyOnceWith(event);
});

it.each(["keyup", "window blur"])(
  "consumes Escape repeats after the last modal closes until %s",
  (release) => {
    const root = roots.create();
    const onClose = vi.fn();
    const renderModal = (open: boolean) => {
      roots.render(
        <OverlayProvider>
          {open && <TestModal label="Example" onClose={onClose} />}
        </OverlayProvider>,
        root,
      );
    };

    renderModal(true);
    const listener = watchDocumentKeydown();
    expect(escape(root.querySelector("dialog button")!).defaultPrevented).toBe(
      true,
    );
    expect(onClose).toHaveBeenCalledOnce();
    renderModal(false);

    expect(escape(document.body, true).defaultPrevented).toBe(true);
    expect(listener).not.toHaveBeenCalled();
    if (release === "keyup") {
      document.body.dispatchEvent(
        new KeyboardEvent("keyup", { key: "Escape", bubbles: true }),
      );
    } else {
      window.dispatchEvent(new Event("blur"));
    }

    const unownedRepeat = escape(document.body, true);
    expect(unownedRepeat.defaultPrevented).toBe(false);
    const freshPress = escape(document.body);
    expect(freshPress.defaultPrevented).toBe(false);
    expect(listener.mock.calls).toEqual([[unownedRepeat], [freshPress]]);
  },
);

it("dismisses stacked modals in order and restores focus to the lower one", () => {
  const root = roots.create();
  const lower = vi.fn();
  const upper = vi.fn();
  const renderModals = (stacked: boolean) => {
    roots.render(
      <OverlayProvider>
        <TestModal label="Lower" onClose={lower} />
        {stacked && <TestModal label="Upper" onClose={upper} />}
      </OverlayProvider>,
      root,
    );
  };

  renderModals(false);
  const lowerButton = root.querySelector("dialog button")!;
  renderModals(true);
  escape(root.querySelector('[aria-label="Upper"] button')!);
  expect(upper).toHaveBeenCalledOnce();
  expect(lower).not.toHaveBeenCalled();

  renderModals(false);
  expect(document.activeElement).toBe(lowerButton);
  expect(escape(lowerButton, true).defaultPrevented).toBe(true);
  expect(lower).not.toHaveBeenCalled();
  lowerButton.dispatchEvent(
    new KeyboardEvent("keyup", { key: "Escape", bubbles: true }),
  );
  escape(lowerButton);
  expect(lower).toHaveBeenCalledOnce();
  expect(upper).toHaveBeenCalledOnce();
});

it("dismisses the modal on a backdrop click", () => {
  const root = roots.create();
  const onClose = vi.fn();
  roots.render(
    <OverlayProvider>
      <TestModal label="Example" onClose={onClose} />
    </OverlayProvider>,
    root,
  );
  root.querySelector<HTMLElement>(".modal-panel")!.click();
  root.querySelector<HTMLButtonElement>("dialog button")!.click();
  expect(onClose).not.toHaveBeenCalled();

  root.querySelector("dialog")!.click();
  expect(onClose).toHaveBeenCalledOnce();
});

it("routes a native cancel request through the close callback", () => {
  const root = roots.create();
  const onClose = vi.fn();
  roots.render(
    <OverlayProvider>
      <TestModal label="Example" onClose={onClose} />
    </OverlayProvider>,
    root,
  );
  const event = new Event("cancel", { cancelable: true });
  root.querySelector("dialog")!.dispatchEvent(event);
  expect(event.defaultPrevented).toBe(true);
  expect(onClose).toHaveBeenCalledOnce();
});
