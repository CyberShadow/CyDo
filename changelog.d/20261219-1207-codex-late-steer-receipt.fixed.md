Codex tasks settle after Interrupt when a steered message is acknowledged late

CyDo processes the steered message receipt before publishing the turn result. This keeps a late acknowledgement from leaving a finished task stuck in the working state.
