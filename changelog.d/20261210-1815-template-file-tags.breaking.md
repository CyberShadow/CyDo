Templates can no longer use `include`, `import`, `from … import`, or `extends`

These tags now fail when CyDo parses a template. Files loaded by these tags resolved relative to the server's working directory and were outside CyDo's hot-reload watch. To insert a file's contents, use `read_file` in a template that provides it, with an absolute path or a path starting with `~`.

Plain `set` assignments inside a loop or block stay local, and assignments inside an `if` stay in its enclosing scope. To share state across loop or block scopes, update a field on a `namespace()` created outside the loop or block.
