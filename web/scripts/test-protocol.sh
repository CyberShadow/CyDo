#!/bin/sh
# Usage: test-protocol.sh [PROTOCOL_CONFORMANCE_EXECUTABLE]
set -eu

if [ "$#" -eq 0 ]; then
  (cd .. && dub build -q cydo:protocol-conformance)
  set -- ../build/cydo_protocol-conformance
fi
samples=$(mktemp -d)
trap 'rm -f "$samples/protocol.ts" "$samples/samples.ts"; rmdir "$samples"' EXIT
"$1" "$samples"
npx tsc --pretty --noEmit --strict --target es2022 --skipLibCheck "$samples/samples.ts"
