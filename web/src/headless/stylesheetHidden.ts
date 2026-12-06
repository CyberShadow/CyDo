export const stylesheetHidden = {
  display: [
    ".tool-view-file",
    ".hamburger-btn",
    ".sidebar-backdrop",
    ".task-panel-mobile-action",
    ".conversation-overview .file-viewer-close",
    ".permission-prompt-form > .permission-prompt-tool-details:empty, .permission-prompt-input > .tool-input-formatted:empty",
    '.status-band:not([data-status="starting"], [data-status="working"]) > .sb-layer-working, .status-band:not([data-status="compacting"]) > .sb-layer-compacting, .status-band:not([data-status="ending"]) > .sb-layer-ending',
  ],
  visibility: [".task-bar-id > :first-child:not(:only-child)"],
} as const;
