Codex `apply_patch` previews show line numbers only when the position is known

Chunks with an unknown position show their own `@@` header and omit line numbers. Rendered Markdown previews include chunks with end-of-file markers, headerless first chunks, blank context lines, and lines that resemble diff headers. Lines starting with `+++` also appear in new-file previews.
