# Contributing to CyDo

This guide is for people and coding agents working on this repository.

For a general overview of the project and high-level direction, please see @docs/VISION.md.

## Development Environment

All dependencies (D compiler, Node.js 22, npm, etc.) are provided by Nix.
Use `nix develop -ic` to prefix commands, or enter `nix develop` interactively.
Configy builds from `.deps/configy`, which the dev shell prepares from `patches/` (re-enter the shell after the patch changes).

**One-time setup:**
```bash
git config core.hooksPath .githooks   # Gate updates of next and master on nix flake check
```

**Build & run:**
```bash
nix develop -ic dub build                          # Build backend → build/cydo
nix develop -ic env -C web npm ci                  # Install frontend deps
nix develop -ic env -C web npm run build           # Build frontend → web/dist/
nix develop -ic dub run                            # Build + run backend (serves on :3940)
nix develop -ic build/cydo init                    # First run: write commented ~/.config/cydo config
nix develop -ic build/cydo passwd                  # Set the sign-in password
nix develop -ic env -C web npm run dev             # Frontend dev server with hot reload
```

**Production build (sandboxed, no incremental):**
```bash
nix build         # Build the full application
```

To investigate a new Claude Code CLI build (for example before bumping the pin), see `docs/claude-aot.md`.

**Testing:**
```bash
nix flake check   # Run all tests — the single "all tests pass" command
nix eval .#checks.x86_64-linux --apply builtins.attrNames   # List individual checks
nix build -L .#checks.x86_64-linux.{unittests,typecheck}    # Run selected checks
nix develop -ic env CYDO_TEST_GIT_BIN="$(command -v git)" dub test                          # Run D unit tests and list skipped external tests
nix build -L .#checks.x86_64-linux.unittests       # Run all D unit tests
nix develop -ic env -C tests CYDO_TEST_AGENT=claude playwright ...        # Invoke Playwright directly
```

`dub test` writes `build/cydo-test-application`. Test-enabled backend
libraries go under `build/unittest/`.

Set `CYDO_TEST_EXTERNAL=1` to enable external unit tests. They require the
absolute fixture paths provided by the Nix unit check.
The runner clears the environment to PATH and the declared test inputs, unsets
HOME, and runs from an empty private cwd with a private TMPDIR. Tests pass
private config directories explicitly. Tests that exercise HOME or other
environment inputs set them through `ScopedEnv` or `sandbox.env`.

The `typecheck` check also type-checks samples serialized by the backend
against the generated protocol. Run it locally with
`nix develop -ic env -C web npm run test:protocol`.
The `frontend-unit-tests` check compares captured test-stream bases with the D index. Run it locally with `nix develop -ic env -C web npm run test:references`.
Each e2e test is its own check, named
`e2e-<kind>-<agent>-<spec>-L<line>` (for example,
`e2e-harness-ui-codex-basic-flow-L12`), so a spec or a single test can be run on
its own. Checks build
from the git-tracked tree: `git add` new files before running them.

The `release-checking-residue` check verifies that the release binary excludes
the catalog publication verifier.

The `windows-semantics` check compiles the production modules in
`scripts/windows/semantic-allowlist.txt` for Windows on Linux without linking.
When a change ports a module to Windows, add it to the sorted allowlist.
Remove an entry only when its module is deleted or renamed. Run the check with
`nix build -L .#checks.x86_64-linux.windows-semantics`.

**Taking screenshots**

Run screenshot scripts via `nix develop -ic` to use the flake's browser fonts.
Capture the real app at a fixed viewport, in both themes for visual changes.
Check the screenshots for missing glyphs.

**Branches:**

- Work lands on `next`. The integrator may rewrite `next` to fix a landed
  commit that has not reached `master` yet, instead of stacking a fix on top.
- `master` is the release branch. It is only fast-forwarded to `next` when a
  release is made, and every push to `master` publishes a release.
- CI builds and smoke-tests the release tarball on pushes to both branches,
  through a shared Cachix cache, so the `master` push reuses the outputs built
  for `next`. Both branches must keep CI green.

**Testing policy:**

- **The tips of next and master must always pass `nix flake check`.** Only
  CyDo's integrator singleton lands work on next, and it runs the full
  `nix flake check`
  on the exact tree it lands. It sends work back when the checks fail. The
  `reference-transaction` hook in `.githooks` rejects any update of next or
  master to a commit whose checks have not all been built, unless the commit
  is already on the branch's upstream (so pulling published history is not
  gated).
- **Everyone else runs the checks relevant to their change**, not the full
  suite: the unit tests, typecheck and linters for the code they touched, and
  the e2e specs that exercise the affected area. Use judgment — a protocol or
  driver change can affect e2e tests in every agent project, so run those
  too. Do not submit work you know to be broken.
- **Every commit on next and master should be green**, so that history stays
  bisectable. When a test failure is traced to a commit in your branch, fold
  the fix into that commit (`git commit --fixup=<commit>` then
  `git rebase --autosquash`) instead of adding a separate "fix tests" commit
  on top. The same applies to work sent back by the integrator.
- Per-commit checks are a handoff gate, not something to repeat after every
  fix. While addressing review findings, run only the checks that cover the
  changed code, on the tip. Once the series is final, build every commit and
  run the relevant checks once, before submitting it.
- If a test fails and the failure looks flaky (non-deterministic, unrelated to
  the change), agents running inside CyDo report it to the `flaky_tests`
  singleton with `mcp__cydo__Request` when that tool is available. Give the check
  name, the failing output or log path, and the commit, and say whether you
  want the answer now or after the fix has landed. Then retry the check. If it
  fails consistently, treat it as a real regression. For the full suite, retry with
  `nix --option keep-going true flake check`.

**Review scope:**

- Reviewers and verifiers never report a case whose fix would extend CyDo
  beyond its [operating assumptions](docs/assumptions.md). This covers every
  exclusion there, for example: transcript rows or field types no released
  harness writes, live behaviour of a non-pinned harness version, requests the
  frontend never sends, a hand-edited database, or concurrent conflicting
  actions on one task. Note such a case as an accepted limit at most, never as
  a defect. Implementers and overseers reject such findings instead of adding
  code for them.
- A backend crash on external input is still a defect. Its fix is a clean,
  isolated rejection, not compatibility handling.

**UI changes:**

- Before presenting a visible change, have it reviewed as described in
  "Checking visual changes" in `docs/ui-style.md`.
- The handoff lists every visible state with its screenshots in both themes.
  The owner reviews them before the work goes to the integrator.

**Formatting:**
```bash
cd web && npm run fmt   # Run prettier on frontend sources
```

### Running Windows checks

The host Nix daemon needs the VM registered as an `x86_64-windows` builder.
See the [Windows builder setup](docs/windows-vm-setup/README.md#register-with-the-linux-hosts-nix-daemon).
Run a check with `nix build -L .#checks.x86_64-windows.<name>`. Windows
checks are opt-in for now and the integrator skips them.

If the VM is off, Windows builds fail with an SSH connection error.
Start it with `virsh -c qemu:///system start cydo_windows_builderdefault`.

## Documentation

README.md is the landing page: the pitch and feature list, the task type
table, the support matrix, install commands, and pointers to further
documentation. Do not add feature or operational detail to it.

- Document a configurable feature in the comments next to its key in
  `source/cydo/cli/init_templates/config.yaml` or `task-types.yaml`.
- Document running and deploying CyDo (runtime tools, server environment
  variables, services, remote access, shutdown) in `docs/deployment.md`.
- Keep systemd unit settings, and the reasons for them, only in
  `packaging/cydo.service`. Other documents point to it.
- Put technical or contributor-facing detail in `docs/` or this file.

### Adding a setting

1. **Choose the file** by the rule under "Which file a setting belongs in" in `source/cydo/cli/init_templates/config.yaml`. Machine access and resource use go in `config.yaml`. Role behaviour goes in `task-types.yaml`.
2. **Choose the levels.** Start with the fewest that make sense. Accept a new task-type field in `task_type_defaults`, unless a default would do nothing or mislead. The build fails until the field is in `TaskTypeDefaults` or on the exclusion list with a reason.
3. **Keep one feature in one block.** Group related fields, and split them across the two files only when step 1 requires it.
4. **Do not trust the repository.** A project file must not loosen anything the operator set in `config.yaml`.
5. **Make layers work.** Distinguish an unset value from an explicit false or empty one where the resolver needs to, and make every default cancellable with an explicit value. Do not set a field accepted by `task_type_defaults` on a shipped type without a reason, because it hides users' defaults.
6. **Document and check it.** Add the template entry and the complete-example key. Call `assertKeys` in `source/cydo/cli/initialize.d` for each new nested struct.

## Changelog

Add one `changelog.d/YYYYMMDD-HHMM-<slug>.<category>.md` fragment in UTC
for each user-visible change. Keep only valid fragments in `changelog.d/`.
Skip internal-only changes.

- `breaking` for changes that require users to adapt.
- `highlight` for the handful of major features in a release.
- `new` for minor features.
- `improved` for changes to existing behavior, including non-breaking removals.
- `fixed` for bug fixes, including security fixes.

Write a one-line headline about what users notice. Use only single-backtick
code spans as markup. Outside code spans, avoid backticks, asterisks,
underscores, square brackets, backslashes, tildes, autolinks, raw HTML,
character references, and leading Markdown block markers. Follow the headline
with a blank line and a required Markdown body explaining what changed and
how to use it. Write each paragraph on one line.
Keep the body self-contained: close every code fence, HTML block, and comment,
and use inline links because reference definitions apply to the whole document.
Check the rendered preview with `node packaging/release/notes.mjs . v0.0.99999`.
Use an optional final `Commits:` line with commit hashes or ranges to override
the automatic link to the commit that added the fragment.

When changing something with an unreleased fragment, edit that fragment.
Omit entries for bugs introduced and fixed before release. A fragment is
released once it is in `master@{upstream}`. Check with
`git log master@{upstream} -- changelog.d/<file>`.

For `breaking` changes, explain what users must do. Breaking changes include
renamed or removed config keys or task-type fields, changed CLI commands or
flags, persisted data or state unreadable by older or newer versions, a newly
required runtime tool, or a raised minimum agent CLI version.

## Commit Messages

- Prefer `type(scope): imperative summary` in lowercase when a conventional
  type fits, for example `fix(codex): align mock text streaming with current
  protocol`.
- Choose a conventional type that best matches the change instead of inventing
  alternate subject formats.
- Keep the subject concise, imperative, and without a trailing period.
- Leave a blank line before the body. Use the body to explain what changed and
  why, and wrap it at roughly 72 columns.
- Split unrelated changes into separate commits instead of combining them under
  one message.

Playwright e2e specs live in `tests/harness-ui/`, `tests/ui/`, and
`tests/failure/`. They run against the mock LLM API server in
`tests/mock-api/server.mjs`.

## Architecture

See [Worktree lock](docs/worktree-lock.md) for admission, lifecycle and coverage limits.

To operate the running CyDo server from a task (sign in, list/drive tasks), see `docs/operating-cydo.md`.
To update the Claude Code pin and review its protocol, see `docs/claude-cli-upgrades.md`.
Design within the [operating assumptions](docs/assumptions.md). Cases they exclude are out of scope. Fail fast where cheap and add no recovery machinery for them.

CyDo wraps Claude Code CLI (`claude --input-format stream-json --output-format stream-json`) and other agentic coding software (Codex, Copilot) in a web UI with WebSocket-based real-time streaming, multi-session management, and SQLite persistence.

### Backend (D + ae library)

Single-threaded async event loop (`ae.net.asockets.socketManager`). Serves HTTP on port 3940.

- `source/cydo/app.d` — Entry point: HTTP server, WebSocket handler, session routing, message broadcasting
- `source/cydo/agent/claude.d` — Spawns `claude` CLI process, formats NDJSON input, handles output stream
- `source/cydo/agent/process.d` — Wraps posix pipes/signals, async I/O via `FileConnection`/`Duplex`/`LineBufferedAdapter`
- `source/cydo/agent/session.d` — `AgentSession` interface (sendMessage, interrupt, stop, callbacks)
- `source/cydo/storage/persistence.d` — SQLite persistence (sessions table, session history loading from Claude's JSONL files)

Key ae modules used: `ae.net.http.*`, `ae.net.asockets`, `ae.sys.process`, `ae.sys.database`, `ae.utils.json`.

**Backend layering.** The rules live in `scripts/layering/layers.txt`.
Import ae JSON parsing only through `cydo.foundation.json`. Its `jsonParse`
returns owned decoded strings and lets `JSONFragment` and `JSONExtras`
borrow from the parse input. Use `OwnedJSONFragment` or `OwnedJSONExtras`
for JSON that outlives that input. Parsed `JSONFragment` and
`const(char)[]` can borrow from the input buffer. Before handing parsed data
to a continuation, promise, stored closure, or class field, project it to
owned values such as `OwnedJSONFragment` via `ownJson` or `string`.
Unit tests and the e2e backend run with `AE_DEBUG_DATA_GUARD`. Reparse owned fragments with
`jsonParse!T(fragment.json)` so decoded strings have independent storage.
Use unrenamed selective imports for `ae.utils.jsonrpc`, `ae.net.jsonrpc`
and its submodules, and `ae.net.http.responseex`. Use the wrapper to parse
JSON-RPC instead of ae's borrowing request and response helpers.
Write JSON only through its `toJson`, which writes a null string as `""`.
Use `Nullable!string` where the receiver needs `null`. Do not call
`HttpResponseEx.serveJson`, which bypasses the wrapper. Accepted limit:
`SerializedObject.from` and ae's JSON-RPC envelopes bypass `toJson` and
still write a null string as `null`.
The checker guards against accidental use of borrowing parsers. Accepted
limits include computed mixins, targets split across strings, and deliberate
circumvention through `__traits(parent, ...)`, template-origin recovery from
wrapper aliases, deprecated qualified lookup after whole or static ae imports,
or whole or renamed imports of other ae modules with private serialization
imports.
Never add allowlist entries. Delete resolved entries and downgrade `prod`
to `test` when only unittest imports remain. Move a needed declaration down,
or move a test up to the lowest component that can import all its dependencies.
Use a `<topic>_test.d` module with `version (unittest):` for new test modules and
widen only the private symbols the moved test uses to `package(cydo)`. Fix the
placement rule when only the module's classification was wrong. Run
`node scripts/layering/check.mjs` locally.
DUB builds `agent`, `auth`, `domain`, `foundation`, `mcp`, `protocol`, and
`runtime` in the `core` sub-package and `workflow` in the `workflow`
sub-package. The root package builds `cli`, `server`, `web`, and the entry
modules. Assign each new top-level source directory in `dub.sdl`.

The `app.d` line-count and test-seam limits live in `scripts/layering/app-ratchet.txt`. Add new code to services and lower the recorded line maximum when `app.d` shrinks.

### Frontend (TypeScript + Preact + Vite)

All source in `web/src/`. Pure functional components with hooks.

Before changing anything visible, read the UI style guide in `docs/ui-style.md`.

- `useSessionManager.ts` — Central custom hook: WebSocket connection, session state map, message dispatch
- `sessionReducer.ts` — Pure reducers for processing Claude output into display state
- Protocol DTOs in `source/cydo/protocol/package.d` generate the untracked module `web/src/generated/protocol.ts`. Nix builds the module, and `npm run dev`, `npm run build`, `npm run build:export` and `npm test` in `web/` regenerate it locally. In a fresh worktree, run `npm run generate` in `web/` after `npm ci` before using `tsc`, ESLint or an editor. Every browser wire type is declared in `cydo.protocol`.
- The protocol fingerprint is the hash of the body of the generated `web/src/generated/protocol.ts` above the fingerprint export. Every browser wire type (WebSocket frames in both directions, nested request payloads, `/_/` HTTP JSON bodies) is declared in `cydo.protocol` and emitted by the generator. Never hand-write a wire type in another D module or in TypeScript. Derive TypeScript-only helpers from generated names. When the backend wire behaviour changes without a type change (a field or value’s meaning, frame ordering, the handshake, how a request is handled), edit the `@WireSemantics` text on the affected type, field or enum member, or on `ProtocolRules` for socket-wide rules, then run `npm run generate`. The hash excludes `///` comments.
- **Inspectable source.** Every event that changes what the UI shows must be reachable from some message's View source (its `rawSource` and sequence), so any rendered state traces back to the agent output that produced it. The only exemptions are a transient status value the model never sees and the next measurement supersedes, such as the context-window meter (`session/context_usage`), and a pending agent form or link (`agent/dialog_source`), which the harness records nowhere. Such an event is still a sequenced task event that carries the native reply, push or request as its raw source. It attaches to no message, and dev mode exposes its source next to the value or form it drives. Do not apply the exemption to anything rendered in the conversation or anything that reaches the model.
- `connection.ts` — WebSocket client class
- `ansi.ts` — ANSI escape sequence parser for colored Bash output
- `highlight.ts` — Syntax highlighting for code blocks. Shiki runs in
  `highlight.worker.ts` in the live app. Export and Vitest use the
  in-process engine.
- Components: `SessionView`, `Sidebar`, `MessageList`, `InputBox`, `AssistantMessage`, `UserMessage`, `ToolCall`, `Markdown`, `SystemBanner`

### Message Flow

1. The browser sends `seal_draft` with the task ID, composer revision, prompt text, uploaded image IDs, remaining composer text, and a fresh outbox item UUID.
2. Backend writes NDJSON to claude's stdin
3. Claude outputs NDJSON on stdout
4. Backend wraps each line with `{sid, timestamp, event}` envelope and broadcasts to all WebSocket clients
5. Frontend reducers process events into renderable state

### Session Lifecycle

- Sessions tracked in SQLite (`sessions` table: sid, claude_session_id)
- Session history loaded from Claude's own JSONL files at `~/.claude/projects/<path>/<uuid>.jsonl`
- Resume via `claude --resume <uuid>`

### Testing Principles

**Test against real software, not mocks.** Integration tests run the real agent
binaries against the HTTPS proxy in `tests/mock-api/`. Never mock the agent
binary.

**Reproduce behaviour, don't simulate it.** Make the real backend and agent
produce the situation under test. Do not fabricate frames, events, or files and
inject them into the WebSocket, page, or reducer. Browserless `harness` and `backend`
tests use a client that plays the browser's role over `/_/ws` against the real
backend and agent. Planned recorded fixtures for
Vitest will come from recorder harness tests and be checked by
`recorded-fixtures-fresh`. Never hand-write or hand-edit those fixtures.

**Pick the test kind first.** Choose whether the assertion needs a browser and
whether it checks how CyDo drives agents.

| Runner | Every agent | Default agent |
| --- | --- | --- |
| Playwright | `tests/harness-ui/` | `tests/ui/` |
| Browserless Node runner | `tests/harness/` | `tests/backend/` |

`ui` and `backend` tests never name an agent. State the reason for each
capability tag in `harness-ui` or `harness` in a line comment immediately
above the test. Presentation variants belong in
Vitest on a recorded fixture. Process-failure tests live in `tests/failure/`.

All Playwright specs and custom fixtures derive from the `test` exported by
`tests/playwright-fixtures.ts`, directly or through a shared fixture. Use the
root `agentType` fixture. The manifest check verifies the registered fixtures
for every test. Set `CYDO_TEST_AGENT` explicitly when running Playwright directly.

For a browserless test, add a `*.test.ts` file in `tests/harness/` or
`tests/backend/` and register it with
`harnessTest(title, options, async ({ client, agentType, backend }) => { … })`
from `tests/lib/harness.ts`. Drive the backend through the client and use
`client.waitFor` to assert on reduced task state.
For markup rendered from task state, build a view with `taskView(client,
tid)` or `welcomeView(client)` and query it with the locator adapter from
`web/src/headless/locator.ts`. It runs the pinned Playwright engine on an
isolated DOM snapshot of the real components and supports `locator`,
`getByText`, `filter`, `first`/`last`/`nth`, the reads `count`,
`isVisible`, `textContent` and `getAttribute`, and `expect(...)` with
`toBeVisible`, `toHaveCount`, `toHaveText`, `toContainText`,
`toHaveAttribute` and `toBeEnabled`/`toBeDisabled`. When porting a
browser assertion, copy master's chain literally. The only rewrites are
`page` → view, `[style*="display: contents"]` → `view.pane`, and dropping
`{timeout}`. Tag each site `// master <spec>:<line>`. A strengthening is
an extra tagged expectation, never a replacement. S2 requires a unique
user-message row containing the submitted prompt. The first prompt can appear
with the session-start preface in a system-styled user row. `:visible` means
"present in the snapshot". The adapter throws if a `:visible` step
matches more than one element, or matches inside a subtree hidden by
`hidden`, inline `display:none`/`visibility:hidden`, a closed `<details>`
or a desktop-hidden stylesheet rule outside container queries. A
two-compound descendant or child selector checks its matched ancestor.
Other non-subject `:visible` compounds fail explicitly. Native pseudos
require parity coverage and an allowlist entry. Each V1 ledger ID
authorizes one source-mapped call site and one visible step. The
markup-hidden check still applies to every candidate in the active pane. Positive
visibility reads also check their resolved match for markup-hidden ancestors.
Role queries, layout, computed style, interactive CSS state pseudos,
interactions and hiddenness assertions stay in Playwright. In `harness`, set `only` or
`except` with a `because` string when an agent capability restricts the test.
The runner checks backend exit and unknown agent data after the test.
Use `allowUnknownAgentData` only in tests that assert on that data themselves.
Run the cell by its `e2e-<kind>-<agent>-<stem>-<slug>` check name.
