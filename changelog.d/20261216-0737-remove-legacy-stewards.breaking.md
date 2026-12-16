Remove legacy steward task-type fields and built-in approval-gate types

The unused approval-gate steward schema has been removed from task-type definitions. Delete `steward`, `steward_domain` (on task types), `knowledge_base`, `serial`, `requires_approval`, and node-level task-type `prompt_template` from any user or project `task-types.yaml` overlay or pack, because CyDo rejects unknown keys when loading task types.

Move any node-level task-type `prompt_template` onto the incoming `creatable_tasks`, `continuations`, `on_yield`, or `user_entry_points` entries that start that type, and replace any `{{knowledge_base}}` placeholder in custom prompts with a literal path.

The built-in `steward_quality` and `steward_security` task types, their prompt files, and the `steward-quality` and `steward-security` icons have been removed; update any `icon: steward-quality` or `icon: steward-security` references to `icon: steward`. Steward review is replaced in this release by steward singletons defined under `singletons:`.
