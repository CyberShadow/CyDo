#!/bin/sh
exec bash -c '
  set -euo pipefail

  # Consume the marker on the manual resume only. Undo can then start a
  # replacement session with the ordinary initialize handshake.
  gate="$CLAUDE_CONFIG_DIR/cydo-test-hold-resume"
  for arg in "$@"; do
    if [[ "$arg" == --resume && -f "$gate" ]]; then
      rm "$gate"
      # Leave stdin and the process ID with Claude so CyDo can stop it
      # normally. Drain stdout through EOF, withholding its first control
      # response (initialize) while forwarding subsequent shutdown output.
      exec > >(
        initializing=1
        while IFS= read -r line; do
          if [[ "$initializing" == 1 && "$line" == *\"type\":\"control_response\"* ]]; then
            initializing=0
            touch "$gate.ready"
          else
            printf "%s\n" "$line"
          fi
        done
      )
      break
    fi
  done

  exec "$CYDO_REAL_CLAUDE_BIN" "$@"
' claude-hold-resume-output "$@"
