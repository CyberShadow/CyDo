The file viewer keeps available diffs and omits stale content

Diff retains an edit's line changes when the whole file cannot be reconstructed. Source reports that content is unavailable after an edit with an unknown result. Codex patch chunks get line numbers when replay establishes their position. Otherwise Diff and Source show the available changes with blank gutters.
