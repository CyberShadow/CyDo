Antigravity tasks take their title from Antigravity's own conversation title

Antigravity tasks now adopt the conversation title reported by Antigravity instead of running a separate title-generation completion. Antigravity title notifications are no longer recorded as `session/summary` rows in the transcript.

Set `native_titles: false` globally or on an agent in `config.yaml` to restore CyDo's generated titles. An empty `prompts/generate-title.md` continues to disable all automatic titles.
