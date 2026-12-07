Resolve chat file and commit links against the task directory

Relative file links and bare commit links use the saved task directory even when the loaded history has no session start event. Links in a sub-task's report can be expanded from the parent conversation and use the sub-task's checkout. The `task_dir` setting must render an absolute path.
