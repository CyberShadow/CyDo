Restore structured shell readbacks for equivalent file paths

Shell cards can recognize a file written and read back with different path spellings. Trailing slashes in the working directory, repeated separators, and explicit current-directory segments are handled automatically. Parent-directory segments in file operands are preserved because they can cross symlinks.
