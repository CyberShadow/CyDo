#!/bin/sh

prompt=""
next_is_prompt=0
next_is_output=0
is_text_output=0

# Probe the sandbox this one-shot runs in, then hold it open for inspection.
probe_title_policy() {
  policy=$CYDO_TEST_TITLE_POLICY_DIR
  hidden=invisible
  if [ -e "$policy/hidden/file" ]; then
    hidden=visible
  fi
  read_only=missing
  if [ -r "$policy/read-only/file" ]; then
    read_only=rejected
    if (: >"$policy/read-only/written") 2>/dev/null; then
      read_only=writable
    fi
  fi
  : >"$policy/gate/started"
  # A builtin read from a FIFO holds the process without spawning children.
  read -r _ <"$policy/gate/release" || exit 1
  printf '%s hidden=%s read-only=%s\n' "$CYDO_TEST_TITLE" "$hidden" "$read_only"
  exit 0
}

for arg in "$@"; do
  if [ "$next_is_prompt" -eq 1 ]; then
    prompt=$arg
    next_is_prompt=0
    continue
  fi

  if [ "$next_is_output" -eq 1 ]; then
    if [ "$arg" = "text" ]; then
      is_text_output=1
    fi
    next_is_output=0
    continue
  fi

  case "$arg" in
    -p)
      next_is_prompt=1
      ;;
    --output-format)
      next_is_output=1
      ;;
  esac
done

if [ "$is_text_output" -eq 1 ]; then
  case "$prompt" in
    *"Generate a concise title"*)
      if [ -n "$CYDO_TEST_TITLE_POLICY_DIR" ]; then
        probe_title_policy
      fi
      if [ -n "$CYDO_TEST_TITLE" ]; then
        printf '%s\n' "$CYDO_TEST_TITLE"
        exit 0
      fi
      echo "CYDO_TEST_TITLE missing from one-shot environment" >&2
      exit 1
      ;;
  esac
fi

exec "$CYDO_REAL_CLAUDE_BIN" "$@"
