Keep agent environment variables off command lines and systemd unit descriptions

Agent launches put environment variables, including tokens such as `CLAUDE_CODE_OAUTH_TOKEN`, on the `systemd-run`, `bwrap` and `env` command lines. Other local users could read them with `ps`, and the systemd user manager wrote them to the journal as the description of the agent scope. CyDo now passes them to the agent through a file descriptor and gives agent scopes a fixed description. Trace-level logs still record the launcher environment of `agy` agents, which includes their variables.

Tokens already in the journal stay there. If you set a token or other secret in the agent environment, replace it after upgrading. Old entries last until the journal is rotated and vacuumed.
