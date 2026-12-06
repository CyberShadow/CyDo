#!/bin/sh
set -eu

CYDO_REFERENCE_STREAMS_OUT=$(mktemp -d)
export CYDO_REFERENCE_STREAMS_OUT
trap 'find "$CYDO_REFERENCE_STREAMS_OUT" -type f -delete; rmdir "$CYDO_REFERENCE_STREAMS_OUT"' EXIT
npx vitest run "$@"
cd ..
dub run -q cydo:reference-parity -- "$CYDO_REFERENCE_STREAMS_OUT"
