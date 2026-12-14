# Pi integration

## Status

Pi is experimental and tested with Pi 1.8.0. CyDo shows Pi in the agent
picker automatically. It is enabled when CyDo can resolve the `pi`
executable and shown as disabled with “(not installed)” otherwise. CyDo
shows an “untested Pi version” notice when `pi --version` differs from 1.8.0.

## Install

Install the tested version and make `pi` available on CyDo's PATH.

```sh
npm install -g @earendil-works/pi-coding-agent@1.8.0
```

With Nix, build the package from the CyDo repository root.

```sh
nix build .#pi-cli
./result/bin/pi --version
```

Add the package's `bin` directory to CyDo's PATH or set `CYDO_PI_BIN` to
the absolute path to the executable. You can also set `CYDO_PI_BIN` in
the agent's `sandbox.env`.

## Log in

Use Pi to sign in to your provider before starting a CyDo task. For
example, this command signs in to Anthropic in a custom profile.

```sh
PI_CODING_AGENT_DIR=/home/you/.pi/work-agent pi auth login anthropic
```

For the default profile at `~/.pi/agent`, run `pi auth login anthropic`
with `PI_CODING_AGENT_DIR` unset. Select a default model in Pi. Pi manages
the provider credentials. Keep the profile writable so Pi can update
credentials and save sessions.

## Configuration

An `agents.pi` entry lets you customize the built-in Pi agent. Use exact
`provider/id` model identifiers. Run `pi --list-models` with the same
`PI_CODING_AGENT_DIR` as your CyDo agent to confirm the provider and model ID.

```yaml
agents:
  pi:
    model_aliases:
      small: anthropic/claude-haiku-4-5
      large:
        model: anthropic/claude-sonnet-4-6
        effort: high
    sandbox:
      env:
        PI_CODING_AGENT_DIR: /home/you/.pi/work-agent
```

By default, the `small`, `medium` and `large` model classes use the
profile's default model. Set a low-cost `small` alias for titles and
development-mode suggestion shadow runs. Pi can mark inline reply chips in
its regular responses. If Pi starts without a model, CyDo reports a startup error
with instructions to configure a default model or set `model_aliases`.

Set `sandbox.env.PI_CODING_AGENT_DIR` to the same profile directory you
used to sign in. Pi stores sessions in
`<profile>/sessions/--<encoded cwd>--/`. CyDo resumes the original session
file, so keep the profile at a stable path.

Pi reads context files such as `AGENTS.md` and `CLAUDE.md` and adds the
skills it discovers to the model's skill catalog. The model can read the
skill files when it needs them. CyDo makes `~/.agents/skills` readable in
the sandbox when the directory exists.

A symlink at `~/.agents/skills` can cause a mount-planning error if its
target is declared `rw` in `sandbox.paths`. Change that target's existing
grant to `ro` if Pi only needs to read it. If HOME itself is mounted
`rw` and the symlink points outside HOME, Pi cannot see the target
unless it is mounted separately. Add a `ro` entry for the target in
`sandbox.paths` to make the skills readable while HOME stays writable.

Pi honors saved project trust from `<profile>/trust.json`. With the same
profile, run `pi` in the directory where the CyDo task actually runs, or
in an ancestor directory you want to trust, and approve that directory.
A task worktree can live outside the original checkout. Pi's RPC mode
never prompts for trust.

CyDo disables discovery of extensions, MCP servers and prompt templates.
It loads its bundled extension for CyDo workflow tools. Sessions have
Pi's native read, bash, edit and write tools and the CyDo tools allowed by
the task type. CyDo uses the git identity `Pi <noreply@earendil.com>` for
sandboxed Pi agents.

## Messages Pi rewrites

If Pi expands a `/skill:name` command sent from CyDo, CyDo shows
“Pi rewrote a CyDo message” and ends the session. A rewritten message
that started a turn stays in Pi's session. When you resume, the conversation
continues from the expanded text.

CyDo rejects a rewritten steer and returns the original text to the
composer. During shutdown, Pi can dequeue the steer at the tool-turn
boundary and save the expanded text in its journal. Check the conversation
after resuming before you resend the steer, since resending it can
duplicate it.

CyDo correlates each submission with the text Pi echoes or queues. Pi's RPC
provides neither the client message ID nor the prepared-text report that
would allow CyDo to track rewritten input. Pi's ACP protocol provides
prepared-text reporting. Prompt templates stay disabled, so `/name`
reaches the model as literal text.

## Support matrix

| Feature | Supported |
| --- | :---: |
| Text prompts, images and steering during a response | ✔ |
| Interrupt and resume, including after a CyDo restart | ✔ |
| One-shot titles and inline reply chips | ✔ |
| Model and effort selection at launch | ✔ |
| CyDo MCP workflow tools, including SwitchMode and Handoff | ✔ |
| Fork, undo and file revert | ✘ |
| Message editing and raw-event editing | ✘ |
| Importing existing Pi sessions | ✘ |
| Live model and effort switching | ✔ Between turns. End the task before clearing an explicitly set model or effort. On resume, Pi applies the profile default for each cleared setting. |
| Pi-native subagents and background commands | ✘ |
| Your Pi skills (model-invoked) | ✔ |
| `/skill:` commands sent from CyDo | ✘ |
| Prompt templates | ✘ CyDo cannot track template expansion. `/name` reaches the model literally. |

## Interrupt and queued messages

**Interrupt** interrupts the current response. Pi immediately starts work on
messages queued before Interrupt, in send order and with their attachments.
A graceful **End** waits for that work to finish. Killing the session or
cancelling the turn returns undelivered text to the composer.

If **SwitchMode** interrupts a Pi turn, Pi keeps the aborted tool
result and CyDo adds a correction message to the conversation. After
**Handoff**, the aborted result stays in the source session and a new
session starts. CyDo leaves Pi session files for Pi to manage.

## Known divergences

- If Pi consumes a steering message after an assistant stop with no
  tool calls, the live conversation shows one result and the replayed
  conversation shows two.
- Pi may clamp effort to a level the model supports, for example from
  `xhigh` to `max`. CyDo shows a notice when that happens.

## Bumping Pi (maintainers)

1. Read the upstream release notes for changes to RPC, the session format
   and CLI flags.
2. Replace `nix/pi/package.json` and `nix/pi/package-lock.json` with the
   release's installer manifest and lock. For workspace entries lacking
   integrity, run `npm view <name>@<version> dist --json`, match
   `dist.tarball` to the lock's `resolved` URL and copy `dist.integrity`.
3. Set `npmDepsHash = lib.fakeHash;` in `nix/pi.nix`, stage the updated
   files for flake visibility, and run `nix build .#pi-cli` to obtain the
   aggregate hash. Pin the reported hash and rebuild. The derivation
   reads the version from the manifest. The lock pins the CLI tarball by
   version and integrity.
4. If the RPC or session format changed, refresh `tests/data/pi/` from
   a real run of the new version. Run `unittests` and every
   `e2e-*-pi-*` check.

   ```bash
   system="$(nix eval --impure --raw --expr builtins.currentSystem)"
   nix build -L ".#checks.$system.unittests"
   nix eval --json ".#checks.$system" --apply builtins.attrNames |
     node -e 'for (const name of JSON.parse(require("node:fs").readFileSync(0, "utf8"))) if (/^e2e-.*-pi-/.test(name)) console.log(name)' |
     xargs -r -I '{}' nix build -L ".#checks.$system.{}"
   ```

   Unknown events, fields, session entry types and session header
   versions fail the Pi checks. Update the driver to handle protocol
   changes explicitly and update the tested version in this guide.

### CI cost

The full matrix includes 63 browserless and 77 Playwright Pi checks,
for 140 Pi checks out of 928 end-to-end checks. A seven-day sample from
`docs/tools/e2e-cell-stats.py` averaged 8.1 CPU seconds per check across
76 Pi Playwright log entries. Applying that rate to the current 77
Playwright checks gives about 0.17 CPU hours. The browserless runner is
outside that report. At the planning estimate of 8–20 CPU seconds each,
the 63 browserless checks add about 0.14–0.35 CPU hours.
