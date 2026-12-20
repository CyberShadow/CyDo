Undo warns when Claude could not restore some files

When Claude could not back up a file before editing it, undoing with file revert left that file unchanged but still reported success. The undo preview now says how many files cannot be restored because a backup failed. After a revert that left files unchanged, CyDo shows a warning with the count instead of a success message. A file rewind that Claude reports as impossible now fails with Claude's error.
