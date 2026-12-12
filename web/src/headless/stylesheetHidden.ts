export const stylesheetHidden = {
  display: [
    ".tool-view-file",
    ".hamburger-btn",
    ".sidebar-backdrop",
    ".task-panel-mobile-action",
    ".task-bar-pool-marker-compact, .agent-picker-pool-status",
    ".conversation-overview .close-btn",
    ".app.welcome-page-container > .sidebar",
    ".permission-prompt-tool-details:empty, .permission-prompt-input > .tool-input-formatted:empty",
    '.status-band:not([data-status="starting"], [data-status="working"]) > .sb-layer-working, .status-band:not([data-status="compacting"]) > .sb-layer-compacting, .status-band:not([data-status="ending"]) > .sb-layer-ending',
  ],
  visibility: [
    ".task-bar-id > :first-child:not(:only-child)",
    ".task-bar-agent-pool::before",
    ".history-window-row.expanding > :is(span, button)",
  ],
} as const;
