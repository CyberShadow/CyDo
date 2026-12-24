Singletons ask you through a dialog instead of plain messages

Singleton tasks are now told that you are not notified when their turn ends, so they put questions and important notices in `AskUserQuestion`, which flags the task for your attention. This also applies to singletons defined in user or project overlays. To change the wording, or remove it with an empty file, override `system_prompts/master/singleton.md`.
