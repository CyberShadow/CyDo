# Inspecting Claude Code AOT builds

The Claude AOT toolkit inspects Linux x64 Claude Code builds for pin-bump
investigations. Its output provides leads for review. The coverage canary and
CI run independently of this toolkit.

Run the commands from the repository root in `nix develop`. Stage A uses Node
22 and GNU tar from that shell. The first fetch of an artifact requires network
access to the Claude installer and npm registries.

## Cache and provenance

The cache defaults to `${XDG_CACHE_HOME:-$HOME/.cache}/cydo-claude-aot`. Set
`CYDO_CLAUDE_AOT_CACHE` to use another directory outside the repository. To
force fresh verification, remove the corresponding `claude/<version>` and
`sdk/<CLI version>` directories together. To refresh a reader, remove its
`bun/format-<number>` directory. Remove the entire cache directory to clear
all artifacts.

The CLI archive is checked against npm's SHA-512 integrity. Its binary SHA-256
must match the installer manifest's Linux x64 checksum. The toolkit finds the
unique SDK with a matching `claudeCodeVersion`, verifies its npm integrity,
and checks that its bundled manifest agrees with the installer on CLI version,
commit and binary SHA-256. SDK files are inspected as data. The CLI cache
records these identities and the verification time in `provenance.json`.
Cache hits re-hash the CLI binary and cross-check provenance against the
cached installer and npm records and the SDK package metadata. Bun readers
use the checksums and revision in `scripts/claude-aot/pins.json`.

## Commands

```sh
node scripts/claude-aot/claude-aot.mjs fetch 2.1.346 2.1.348
node scripts/claude-aot/claude-aot.mjs info 2.1.348
node scripts/claude-aot/claude-aot.mjs strings 2.1.348 --grep 'When the process wrote this message to stdout'
node scripts/claude-aot/claude-aot.mjs layouts 2.1.346 --field sandbox_enabled
```

- `fetch` caches the CLI, matching SDK and Bun reader, then prints their paths
  and provenance. A missing SDK is an error.
- `info` prints the Bun build string, graph flags, module count, format,
  stamp, section sizes, table counts and the reader's uncovered-byte diagnostic.
- `strings` writes one JSON string literal per line. Parse each line as JSON
  to recover the original string, including any embedded line breaks.
  `--grep` applies a JavaScript regular expression to the original string
  before JSON encoding. The raw NUL-delimited dump size and Bun's coverage
  diagnostic appear on stderr.
- `layouts` prints shapes containing any requested field, with slots, flags
  and allocation numbers. Repeat `--field` to look up more fields. Shape and
  allocation numbers identify records within one build.

An argument containing `/` identifies a local file and is labelled
`unverified local file`. The inspection commands need the CLI only, along with
a pinned reader for `info` and `strings`.

## Adding a reader or image format

1. Bisect published `@oven/bun-linux-x64` canaries by date. Verify each test
   tarball against npm's integrity before extracting and running its reader.
   Run `bun build --aot-stored-strings /path/to/claude`; incompatible readers report
   the format they accept and the format in the image.
2. Record the working package name, version, tarball SHA-256, npm SHA-512
   integrity, the extracted executable's SHA-256 (`binarySha256`) and
   `bun --revision` in `pins.json` under the image's format.
3. For a new format, compare WebKit's `AOTImageFormat.h` and
   `AOTProgramTables.h` with the previous format and update the offset table
   in `lib/image.mjs`. For a new stamp in an existing format, verify those
   offsets against the binary before accepting it.
4. Check `info` and `strings` on a known build for each supported format and
   compare a known field's layout with a reference decode.

The toolkit reads private Bun and WebKit structures. A format, stamp or
packaging change may require updating it before inspecting a new build.
Stored strings and layouts provide evidence about field names. Schema
membership and optionality require separate evidence.

## Static diff

Install the web project's TypeScript dependency before comparing SDKs. Run
`nix develop -ic env -C web npm ci` from the repository root. For a pin bump, run `fetch` and `info` to
check both builds, then run `diff` to find changed fields and declarations.
Use `strings --grep` to look up descriptions for specific fields.

```sh
node scripts/claude-aot/claude-aot.mjs diff 2.1.346 2.1.348 --out diff.md
node scripts/claude-aot/claude-aot.mjs diff 2.1.348 2.1.351 --focus type,subtype
```

The header records binary provenance, image and reader versions, and the
reader's uncovered-byte diagnostic. Bold rows flag changes to the Bun
revision, AOT format or stamp. The default string lists show short
identifier-like strings and prose with whitespace and at least 24 characters.
Use `--all-strings` to include the rest.

The layout field-name section lists names added or removed across the whole
image. The layout section compares unique field-name sets. It pairs each
changed new set with the most similar changed old set when at least half the
combined names occur in both. The paired rows show the added and removed
fields. Use `--focus F,…` to limit the layout section to sets containing any
of the listed fields.

The SDK section shows changes to stdout discriminants, control request
subtypes, initialize response keys, and exported declarations. Export keys
come from TypeScript's resolved types, using its standard library and opaque
placeholders for imported types. Functions and variables are listed by name.
Namespace exports use qualified paths, with non-identifier segments quoted
as JSON strings. Classes list instance keys under their export path and
static keys and constructors under `typeof <path>`.

- Ordinary properties use their names. `property:` escapes a name that starts
  with a reserved prefix.
- `source:` preserves computed and private names.
- `type:` describes opaque types and aliases whose keys cannot be resolved.
- `index:` identifies the key type of an index signature.
- `call:` records a call signature.
- `new:` records a construct signature.

Unique-symbol keys use qualified declaration names. External placeholders
have separate opaque symbol keys, and call and construct signatures retain
the source module of imported types.

The inventory reports checker diagnostics as `sdk.d.ts:<line>`. It tolerates
unknown indexed members of opaque external types and untyped properties
whose names remain known. Wire discriminants still require string literals,
and wire member names must be strings. Wrapper JavaScript is parsed for
string literals and marked when they match layout fields, stdout
discriminants or a kebab-case name that resembles a journal row type.

Relative imports, type queries on external values, and external class
heritage are rejected at the SDK line. Keys computed from opaque external
types are not inventoried. Direct filtered mappings and conditional shapes
are rejected when the dependency is visible. Computations hidden behind
generic aliases can evade this check.

Run the SDK inventory fixtures manually with
`node --test scripts/claude-aot/lib/sdk.test.mjs` inside `nix develop`.

Use `--no-sdk` when an SDK is unavailable or when comparing local binaries.
Use `--out FILE` to save the Markdown report. By default it goes to stdout.

## Behaviour diff

Run `behaviour` after the static diff to compare two CLI builds against the
repository's mock API. Version arguments use the verified CLI cache and do
not require the SDK. Local path arguments are labelled `unverified local file`.

```sh
node scripts/claude-aot/claude-aot.mjs behaviour 2.1.348 2.1.351 --out behaviour.md
node scripts/claude-aot/claude-aot.mjs behaviour 2.1.348 2.1.351 --scenario mcp -v
```

By default, the runner uses Bubblewrap to give the mock and CLI a shared
loopback-only network namespace. It gives each process a PID namespace so
ending a run also stops descendants that created a separate process group.
Use `--no-netns` to opt out when Bubblewrap or namespaces are unavailable.
That mode stops the mock and CLI process groups. A detached Bash process
that Claude starts in its own session can outlive a deadline in that mode.
The deadline still reports promptly if a descendant holds an output pipe.
`--verbose` (or `-v`) logs the first CLI's network namespace and the caller's
namespace to stderr. Each run gets a fresh mock, home, config directory,
temporary directory and project, and the runner removes the scratch
directories after recording their journal data. The runner supplies a
fixture API key and a minimal environment.

The default is four repeats per build. Each scenario alternates old and new
builds so both are sampled throughout the run. Use `--repeat N` to change
the number of repeats, and repeat `--scenario` to select from the five scenarios.

- `plain` checks the reply marker.
- `bash` checks the tool result marker and successful completion.
- `detached` waits for the completed task notification and two successful results.
- `mcp` checks the permission round trip, fixture marker and successful completion.
- `controls` checks successful initialize and binary-version responses and an
  error for an unsupported request. A controls-only probe receives those
  responses and exits cleanly without creating a journal because it sends no
  user prompt. The controls scenario therefore requires an empty journal
  surface, and the four prompt scenarios require journal rows.

The report compares the ordered stream and journal separately. Aligned rows
show added or removed keys and projected values such as discriminators,
array lengths and capability set members. The comparison matches unchanged
rows first, then pairs changed rows with the most similar rows of the same
kind between those matches.

The projection walks only containers listed in `projection.mjs` under
`walked`. Other containers contribute only their keys. Only declared UUID
and session fields become links, with relative references to their defining
rows. An **Unclassified containers** list shows paths that the schema has
yet to classify. Add those paths to `walked` or `opaque`, then run
`node --test scripts/claude-aot/behaviour.test.mjs` after capturing
`behaviour` runs for 2.1.330, 2.1.348 and 2.1.351.

A run failure, including a missing marker or a 30-second deadline, is listed
under its scenario and suppresses that scenario's diff. Any run failure
makes the command exit 1.

When a signature's count or order differs across repeats, the report lists
its count in each run and excludes it from both ordered comparisons. A
signature present in every repeat of one version and absent in the other
still appears in the headline, marked `order unstable`. In the 2.1.348
Bash scenario, a final assistant row sometimes came
before the last-prompt, atis-latch and api-request-route bookkeeping rows
and sometimes after them. The unstable rows show that scheduling difference
even when the headline is empty. There is still a small chance that repeats
agree within each build but sample different scheduling variants across
builds, producing a false headline change. Rerun the comparison or raise
`--repeat` to see whether it recurs.

Use `--out FILE` to save the projected Markdown report. By default it goes
to stdout. The report gives the run directory relative to the cache as
`<cache>/runs/<utc>-<old>-<new>/`. Raw captures there are private and include
unprojected stream, journal and process data. Share the Markdown report
when comparing builds.
## Annotated disassembly

Run `trace` to find native construction sites for a field. It takes a CLI
version or a local image path and uses GNU `objdump` from the dev shell.

```sh
node scripts/claude-aot/claude-aot.mjs trace 2.1.346 sandbox_enabled
node scripts/claude-aot/claude-aot.mjs trace 2.1.346 written_at --function 8721 --full
node scripts/claude-aot/claude-aot.mjs selfcheck 2.1.348
```

The trace confirms instruction boundaries from the recorded function entry.
It labels allocator calls with the allocation number, layout shape, fields
and return register. It checks stores against the layout and the capacity
of fixed-size allocators. An `ambiguous` slot lists all names that share its
offset. A site validates only if at least one tracked store for the
requested field has a unique name at its offset. Listings still show
ambiguous matches and mark sites whose requested stores are all ambiguous
as unvalidated. String annotations show loads and their destinations.
Establishing whether a loaded value reaches a particular field requires
separate evidence.
`UNRESOLVED indirect` marks indirect calls and jumps. A direct call to a
recognized selector stub is marked `indirect dispatch: UNRESOLVED`.

By default the trace prints 24-line windows around the evidence. Use
`--window N` to change the width, `--full` for the whole listing, or
`--function N` to restrict the trace to one function.
`--allocator ADDR` and `--string-loader ADDR` can assign a kind to an
unknown stub or affirm its recognized kind. Specify each flag once with
a distinct address. Repeated flags, two assertions on the same address,
and conflicts with the recognized kind exit 2. Accepted assertions are
labelled `(user-asserted)`. An allocator assertion also exits 2 if the command
cannot derive the return register or capacity.
`--string-loader ADDR` labels confirmed immediate calls as user-asserted
loads and reports an unspecified destination when the body cannot reveal it.
If automatic recognition finds no required family, an assertion supplies
that family only when the image contains an instruction-confirmed
immediate call to the asserted target.

For `trace`, exit 0 means at least one function had a validated site.
Exit 1 means no site validated, with rejection reasons for raw candidates.
Exit 2 covers unsupported image contents, recogniser failures and
rejected assertions.
For recogniser failures, the trace lists the most common immediate-call
targets and their body classifications. The dispatcher also exits 1 on invalid
arguments, including malformed or out-of-range option values, and on
operational errors such as local file reads, artifact resolution or
objdump failures.

For a pin bump, run `fetch`, `info`, `diff` and `behaviour` in order.
Use `strings --grep` and `trace` for fields that need closer inspection.
Run `selfcheck` after a Bun or WebKit change. It prints a whole-image
byte-candidate histogram and allocator scores against rotated layouts.
It requires each stub family to be present and at least one shape
allocator to reach 90% agreement among observed stores and beat every
rotation. `selfcheck` exits 0 when both conditions pass, and 2 when
the image contents are unsupported or either condition fails. A measured
run on 2.1.348 took 5 minutes 5 seconds and reached 1.3 GiB peak Node RSS.
If code generation changes and the check fails, update the body
recognisers in `lib/stubs.mjs`. Stub displacements can move even between
builds that share an AOT format.

If installer metadata or npm packaging changes, update the identity checks
in `lib/artifacts.mjs`. Changes to the mock API prompts or listen line can
require updates to the behaviour scenarios or runner. Extend the SDK
inventory when a new declaration form triggers a diagnostic.
