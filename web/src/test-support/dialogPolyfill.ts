// Stand-in for jsdom's dialog methods. Chromium tests cover inertness,
// sequential focus navigation, and close watchers.
if (typeof HTMLDialogElement !== "undefined") {
  const prototype = HTMLDialogElement.prototype;
  if ("showModal" in prototype) {
    throw new Error(
      "Remove the dialog polyfill now that jsdom implements showModal",
    );
  }
  const previousFocus = new WeakMap<HTMLDialogElement, HTMLElement | null>();
  Object.assign(prototype, {
    showModal(this: HTMLDialogElement) {
      if (this.open || !this.isConnected) {
        throw new DOMException("Cannot show this dialog", "InvalidStateError");
      }
      previousFocus.set(this, document.activeElement as HTMLElement | null);
      this.open = true;
      const autofocus = this.querySelector<HTMLElement>("[autofocus]");
      if (!autofocus) throw new Error("Expected an autofocus control");
      autofocus.focus();
    },
    close(this: HTMLDialogElement) {
      if (!this.open) return;
      this.open = false;
      const previous = previousFocus.get(this);
      previousFocus.delete(this);
      if (previous?.isConnected) previous.focus();
    },
  });
}
