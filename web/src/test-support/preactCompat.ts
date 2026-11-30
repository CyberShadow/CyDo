// Production's memo and createPortal imports install compat's global vnode
// hooks. Load them before every test so DOM events behave as they do in the app.
import "preact/compat";
