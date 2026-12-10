Copilot tasks show, fork and undo their full history after Copilot rotates its session log

CyDo reads conversation history from Copilot and uses Copilot to fork and undo. A fork or undo at a prompt now puts that prompt back into the draft. Messages that were unsent or unfinished when CyDo crashed also return to the draft. Reloaded Copilot history shows one result row per run, matching the live view. Copilot messages blocked by policy or failing before entering the conversation return to the draft. Raw event editing is no longer available for Copilot tasks because their history comes from Copilot.

Some Copilot sessions may fail to load after upgrade if an earlier CyDo version appended recovered prompts without timestamps. For an affected session, stop CyDo and Copilot from accessing it, back up the entire session directory, and replace `SESSION_ID` in the command below. Run the command with `jq` installed, then restart CyDo and reload the task. The removed records contain recovered prompts, so keep the backup if you need to copy their text back into a draft. The command assumes the default Copilot profile directory, `$HOME/.copilot`. If you configured another Copilot profile directory, substitute that directory for `$HOME/.copilot`.

```sh
session="$HOME/.copilot/session-state/SESSION_ID"
for journal in "$session"/events*.jsonl; do
    [ -f "$journal" ] || continue
    tmp=$(mktemp "$journal.XXXXXX") || exit 1
    if jq -Rr '
        select((try fromjson catch null |
            if type == "object" and keys == ["data", "id", "type"] then
                .type == "user.message" and
                (.id | type == "string" and test("^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")) and
                (.data | type == "object" and keys == ["content"] and (.content | type == "string"))
            else false end) | not)
    ' "$journal" > "$tmp" && chmod --reference="$journal" "$tmp" &&
        mv -- "$tmp" "$journal"; then
        continue
    fi
    rm -f -- "$tmp"
    exit 1
done
```
