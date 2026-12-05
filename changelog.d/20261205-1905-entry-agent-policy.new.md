Task types can choose the default agent and restrict agents with `allowed_agents`

Entry points now honor the target task type's `agent` expression, which CyDo previously flagged and ignored at root creation. The expression receives the workspace's effective default as `parent_agent_type`. Set `allowed_agents` on a task type, a workspace, or both to restrict new agent choices to configured names. When both lists are present, an agent must appear in both.
