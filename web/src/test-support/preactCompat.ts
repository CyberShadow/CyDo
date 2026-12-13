// Production's memo and createPortal imports install compat's global vnode
// hooks. Load them before every test so DOM events behave as they do in the app.
import "preact/compat";

import { vi } from "vitest";

// jsdom has no layout. Browser coverage exercises layout notifications.

if (typeof window !== "undefined" && typeof ResizeObserver === "undefined") {
  vi.stubGlobal(
    "ResizeObserver",
    class {
      observe() {}
      disconnect() {}
    },
  );
}
