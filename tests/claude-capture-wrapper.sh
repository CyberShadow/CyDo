#!/bin/sh
exec bash -c '
  set -euo pipefail
  : "${CYDO_REAL_CLAUDE_BIN:?CYDO_REAL_CLAUDE_BIN is required}"
  # One-shot commands use different framing and stay outside session capture.
  session_stream() {
    local input= output= flag
    while (( $# > 1 )); do
      flag=$1
      shift
      case "$flag" in
        --) break ;;
        --input-format) [[ "$1" != -- ]] || break; input=$1; shift ;;
        --output-format) [[ "$1" != -- ]] || break; output=$1; shift ;;
      esac
    done
    [[ "$input" == stream-json && "$output" == stream-json ]]
  }
  if ! session_stream "$@"; then
    exec "$CYDO_REAL_CLAUDE_BIN" "$@"
  fi
  : "${CYDO_CAPTURE_DIR:?CYDO_CAPTURE_DIR is required}"
  capture="$CYDO_CAPTURE_DIR/$$"
  terminated=
  trap "terminated=1" TERM
  mkdir -p "$capture"
  exec < <(tee -p "$capture/stdin.ndjson" && touch "$capture/stdin.done") \
       > >(tee -p "$capture/stdout.ndjson" && touch "$capture/stdout.done")
  trap - TERM
  [[ -z "$terminated" ]] || kill -TERM $$
  exec "$CYDO_REAL_CLAUDE_BIN" "$@"
' claude-capture-wrapper "$@"
