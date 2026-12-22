Task directories now live in CyDo's data directory instead of each workspace

The default is now `{{ data_dir }}/tasks/{{ workspace }}/{{ tid }}`. This is usually `~/.local/share/cydo/tasks/<workspace>/<tid>`, or under `XDG_DATA_HOME` if set. On Windows the path is under `%LOCALAPPDATA%\cydo\tasks`. Use the new `data_dir` variable in custom `task_dir` templates. The default keeps workspaces, including the `cydo-config` workspace from `ui.config_editor`, free of new `.cydo/tasks` directories.

Existing task directories stay in `<workspace>/.cydo/tasks`. CyDo reports them in a startup notice and log warning. On POSIX, the notice gives a command that moves the directory and leaves a symlink at the old path. Paths in earlier conversations, sub-task results and Git worktrees keep working after migration, so you can resume those tasks. If `.cydo/tasks` already points to another volume, the command only adds a second symlink to that volume. Moving a regular directory across filesystems copies its contents and takes time and free space. Migrate before creating tasks under the new default. If the destination already exists, merge the directories by hand and symlink one to the other, or keep the old layout.

If tasks were running, start this version once with `cydo server --no-resume-tasks` to leave them paused. Copy the commands from the notice or log, stop CyDo, run the commands, then start CyDo again and unpause your tasks. To keep the old layout and silence the notice, set `task_dir: "{{ workspace_root }}/.cydo/tasks/{{ tid }}"` in `config.yaml`. The example below moves a regular directory. Replace `WS` with the workspace root and `NAME` with the workspace name. Prefer the command CyDo prints, which quotes your actual paths and handles an existing symlink and workspaces sharing a root. You can paste it into an interactive POSIX shell.

```sh
if [ -e ~/.local/share/cydo/tasks/NAME ] || [ -L ~/.local/share/cydo/tasks/NAME ]; then
  echo 'Nothing changed: a destination already exists.' >&2
else
  mkdir -p ~/.local/share/cydo/tasks &&
  mv WS/.cydo/tasks ~/.local/share/cydo/tasks/NAME &&
  ln -s ~/.local/share/cydo/tasks/NAME WS/.cydo/tasks &&
  for wt in ~/.local/share/cydo/tasks/NAME/*/worktree; do
    if [ -e "$wt/.git" ]; then
      git -C "$wt" worktree repair || echo "Repair failed: $wt" >&2
    fi
  done
fi
```

Moving a regular directory can break the relative link of a Git worktree created with `worktree.useRelativePaths`. Such a worktree needs manual repair, and the command prints `Repair failed: ...` for it. For each one, run `git -C REPOSITORY worktree repair WORKTREE`, where `REPOSITORY` is the main repository and `WORKTREE` is the new path of the worktree, such as `~/.local/share/cydo/tasks/NAME/3/worktree`.

Workspace names must now be valid directory names. A name containing `/` is rejected when CyDo loads its configuration.
