Shell commands in tool calls and permission prompts no longer carry a `Command:` label

Expanded Bash and `UnsandboxedCommand` calls, and their permission prompts, show the command on its own again, as before the stacked prompt layout. The working directory of an `UnsandboxedCommand` call is labeled `cwd` like other tool arguments, and keeps its copy button.
