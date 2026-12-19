// Production's memo and createPortal imports install compat's global vnode
// hooks. Load them before every test so DOM events behave as they do in the app.
import "preact/compat";

// jsdom has no layout. Browser coverage exercises layout notifications.
if (typeof window !== "undefined" && typeof ResizeObserver === "undefined") {
  globalThis.ResizeObserver = class implements ResizeObserver {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
}

if (
  typeof window !== "undefined" &&
  typeof IntersectionObserver === "undefined"
) {
  globalThis.IntersectionObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  } as unknown as typeof IntersectionObserver;
}
