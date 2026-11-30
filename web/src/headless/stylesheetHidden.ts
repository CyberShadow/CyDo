export const stylesheetHidden = {
  display: [
    ".tool-view-file",
    ".hamburger-btn",
    ".sidebar-backdrop",
    ".task-panel-mobile-action",
    ".permission-prompt-form > .permission-prompt-tool-details:empty, .permission-prompt-input > .tool-input-formatted:empty",
  ],
  visibility: [".task-bar-id > :first-child:not(:only-child)"],
} as const;
