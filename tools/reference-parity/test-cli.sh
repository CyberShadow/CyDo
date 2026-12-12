#!/usr/bin/env bash
set -eu

checker=${1:?usage: test-cli.sh REFERENCE_PARITY_EXECUTABLE}
captures=$(mktemp -d)
trap 'rm -rf -- "$captures"' EXIT

# Register a message at sequence 1 and a launcher at sequence 2.
write_capture() {
    local event=$1 fields=$2
    cat > "$captures/stream.ndjson" <<'NDJSON'
{"stream":"test","driver":"claude","seq":1,"envelope":{"event":{"type":"item/started","item_type":"user_message","uuid":"user"}},"base":null}
{"stream":"test","driver":"claude","seq":2,"envelope":{"event":{"type":"item/started","item_type":"tool_use","item_id":"tool"}},"row_base":2}
{"stream":"test","driver":"claude","seq":3,"envelope":{"event":{"type":"task/started","task_id":"run","tool_use_id":"tool"}},"base":2}
NDJSON
    printf '{"stream":"test","driver":"claude","seq":4,"envelope":{"event":%s}%s}\n' \
        "$event" "$fields" >> "$captures/stream.ndjson"
}

failed=0
check() {
    local label=$1 expected=$2 event=$3 fields=$4 status=0 output
    write_capture "$event" "$fields"
    output=$("$checker" "$captures" 2>&1) || status=$?
    if [[ $status != "$expected" ]]; then
        printf '%s: expected exit %s, got %s\n%s\n' "$label" "$expected" "$status" "$output" >&2
        failed=1
    fi
}

check_field() {
    local field=$1 absent_event=$2 null_event=$3 positive_event=$4
    local absent_fields=$5 null_fields=$6 positive_fields=$7 positive_base=$8
    local key=,\"$field\":
    check "$field accepts omission" 0 "$absent_event" "$absent_fields"
    check "$field accepts null" 0 "$null_event" "${null_fields}${key}null"
    check "$field accepts the correct sequence" 0 "$positive_event" "${positive_fields}${key}$positive_base"
    check "$field rejects literal -2 in place of omission" 1 "$absent_event" "${absent_fields}${key}-2"
    check "$field rejects literal -1 in place of null" 1 "$null_event" "${null_fields}${key}-1"
    check "$field requires null when the reference is unresolved" 1 "$null_event" "$null_fields"
    check "$field rejects null when the reference does not apply" 1 "$absent_event" "${absent_fields}${key}null"
    check "$field rejects the wrong positive sequence" 1 "$positive_event" "${positive_fields}${key}3"
}

text_start='{"type":"item/started","item_type":"text","item_id":"reply"}'
check_field base "$text_start" \
    '{"type":"item/delta","item_id":"unknown"}' \
    '{"type":"item/delta","item_id":"tool"}' ',"row_base":2' '' '' 2
check_field anchor_base \
    '{"type":"agent/context","owner":{"kind":"message","id":"user"}}' \
    '{"type":"agent/context","owner":{"kind":"message","id":"user"},"setup_anchor":"unknown"}' \
    '{"type":"agent/context","owner":{"kind":"message","id":"user"},"setup_anchor":"user"}' \
    ',"base":1' ',"base":1' ',"base":1' 1
check_field launcher_base "$text_start" \
    '{"type":"task/notification","task_id":"unknown"}' \
    '{"type":"task/notification","task_id":"run"}' ',"row_base":2' ',"base":null' ',"base":null' 2
check_field row_base \
    '{"type":"item/delta","item_id":"tool"}' \
    '{"type":"turn/stop","parent_tool_use_id":"child"}' \
    '{"type":"turn/stop"}' ',"base":2' '' '' 2
check 'duplicate start names the original block and row' 0 \
    '{"type":"item/started","item_type":"tool_use","item_id":"tool"}' ',"base":2,"row_base":2'

exit "$failed"
