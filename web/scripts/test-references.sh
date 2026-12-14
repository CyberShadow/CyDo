#!/bin/sh
set -eu

CYDO_REFERENCE_STREAMS_OUT=$(mktemp -d)
export CYDO_REFERENCE_STREAMS_OUT
trap 'find "$CYDO_REFERENCE_STREAMS_OUT" -type f -delete; rmdir "$CYDO_REFERENCE_STREAMS_OUT"' EXIT
npx vitest run "$@"
if [ "$#" -eq 0 ] || [ -f "$CYDO_REFERENCE_STREAMS_OUT/outline-streams.jsonl" ]; then
  diff -u src/testing/outline-streams.jsonl "$CYDO_REFERENCE_STREAMS_OUT/outline-streams.jsonl"
fi
cd ..
dub run -q cydo:reference-parity -- "$CYDO_REFERENCE_STREAMS_OUT"
