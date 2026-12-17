# Claude protocol inspection

See [Upgrading the Claude Code pin](../../docs/claude-cli-upgrades.md) for the
review manifest, SDK extraction, capture comparisons, and AOT layout tools.

The SDK extractor uses TypeScript's type checker to resolve object shapes,
properties and discriminants. It inspects declaration syntax for the
`SDKControlRequestInner` union of named request references and for the
`Query` interface used by `rewind_files`. Responses are paired by the
`SDKControl<X>Response` naming convention, with `Query.rewindFiles` as the
fallback for `rewind_files`. Other response names require review and capture
coverage. Extraction rejects compiler diagnostics except for the exact
[unresolved dependency allowlists](../../docs/claude-cli-upgrades.md).
It rejects unresolved dependencies of inventoried shapes, duplicate names,
merged declarations of looked-up names, non-object shapes (including
`any`, `unknown`, `never` and type parameters), index signatures, unresolved
heritage bases, missing required or optional discriminants, non-string-literal
discriminants, slashes in wire types, duplicate control subtypes, and unexpected
forms of `SDKControlRequestInner` or `Query.rewindFiles`. The latter requires one
non-generic signature on a non-generic interface and a global `Promise` return
with one type argument.

The capture checker inventories LF-terminated records and diagnoses any
unterminated tail. Each record is decoded as strict UTF-8 and passed directly
to `JSON.parse`, including empty records. Each record is inventoried or
diagnosed. Routing values determine frame kinds, request operations,
response attribution and mirror row types. Request IDs are process-local,
and reused request IDs or multiple host replies are ambiguous and diagnosed.
A response is attributed to its host request or to its CLI request as an
echo of the whole matching host reply envelope. Expectations assert that a
kind appeared on the wire. The driver owns frame validity, handling,
response counts, and cancellation targets.
