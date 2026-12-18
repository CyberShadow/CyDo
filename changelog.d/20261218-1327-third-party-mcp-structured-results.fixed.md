Third-party MCP results preserve the agent's text

Codex and Copilot show the forwarded result text and keep the structured payload in Raw. If the agent forwards only a structured payload, the result shows its fields directly. Server-defined payload keys no longer produce unknown-field warnings. Claude MCP results recognize the standard result envelope while preserving it in Raw.
