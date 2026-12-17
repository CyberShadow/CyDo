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
