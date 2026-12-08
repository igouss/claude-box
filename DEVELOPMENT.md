# Developing claude-box

How it works inside, the Restate service in detail, and the tests. For using it, see [README.md](README.md).

## Layout

| Path | What it is |
|---|---|
| `claude-box` | the command (bash); also `claude-box-exec`, the shell prefix Claude Code calls |
| `lib/` | its parts, sourced by it: `box.sh` (a box at run time), `up.sh` (making a box), `commands.sh` |
| `flake.nix` | `lib.mkBox`, `claudeBoxes`, `nixosModules`, `homeManagerModules`, packages, checks, template |
| `nix/box.nix` | the guest: options under `box`, and the NixOS configuration around them |
| `nix/runner.nix` | `mkBox`: builds the guest and the programs `claude-box-vm`, `claude-box-vm-stop`, `claude-box-ns` |
| `nix/devshell.nix` | turns a dev shell derivation into a file a shell can source |
| `nix/package.nix`, `nix/service.nix` | the CLI and the Restate endpoint as packages |
| `nix/rex-rune-sandboxed.nix` | Rex Rune, a third-party Rex client, wrapped in bubblewrap |
| `nix/home-manager.nix` | `programs.claude-box` |
| `nix/checks.nix` | the tests |
| `envs/` | the environments this flake brings; `envs/<name>.nix` or `envs/<name>/default.nix` |
| `service/` | the Restate endpoint (TypeScript) |
| `template/` | what `nix flake init -t` writes |

## How a box is put together

Claude Code hands every shell command to `CLAUDE_CODE_SHELL_PREFIX`, which is `claude-box-exec`. Hooks
come through the prefix too and stay on the host; a Bash tool command is recognized by the way it ends
(it records its working directory in Claude Code's temporary directory) and goes into the box. The
recorded directory is rewritten from the box's path back to the host's.

The guest knows nothing of the project, the user or the host, so an environment is one pure build
that serves every directory. What differs per box is `box.json` in `~/.local/state/claude-box/<box>`,
written by the command and given to the guest at boot as the systemd credential `claude-box.facts`
(qemu `fw_cfg`): the box's name, the ssh key that may log in, the shares with their mount points,
directories and links to create, and the kache and Restate settings. The service `claude-box-facts` in
the guest applies it before sshd starts.

- **Shares** are virtiofs, one `virtiofsd` per share, run as the user without a sandbox of its own. The
  guest's user is always uid 1000; when the host user is not, virtiofsd translates
  (`--translate-uid map:1000:<uid>:1`).
- **ssh** arrives at a unix socket (qemu user networking, `hostfwd=unix:...`) under
  `$XDG_RUNTIME_DIR/claude-box`, with one shared connection per box.
- **The VM** is the transient user unit `claude-box-<box>`, started with `systemd-run`; its `ExecStop`
  presses the guest's power button.
- **Commands** run through `claude-box-enter` in the guest, which sources the environment's profile,
  the dev shell the box was built with, what the facts added, and the project's dev environment
  resolved on the host, in that order.
- **The host's nix daemon** (`box.store = "host"`) is reached over a second, closed qemu network whose
  one address runs `socat` to the daemon socket. `box.store = "overlay"` uses microvm.nix's writable
  store overlay on a disk image, with the host's store database loaded at each boot.
- **The namespace backend** (`claude-box-ns`) runs `claude-box-enter` under bubblewrap with the guest's
  `/etc` and system profile, the same shares as binds, a cleared environment and the host's network.

- **`--inside`** runs the Claude Code program itself in the box over `ssh -t`. The program is the ELF
  that the host's `claude` wrappers end in (`$CLAUDE_BOX_CLAUDE_BIN` overrides), shared read-only at
  `/opt/claude`; the host's `~/.claude` is shared as the box user's, and `~/.claude.json` is copied into
  the box's home once. The project is mounted under its host path, so Claude Code's per-project
  conversations and memory are the same on both sides, and `/work/<name>` is a link to it. The session
  id reported on exit is the one the session started with. Asking for it on a box made without it
  rewrites the facts and restarts the VM; there is no way back but `rm`.

- **`--rex`** is `--inside` without a window: `rex` is put into the box user's `~/.local/bin`, where
  Rex looks for it over ssh: a link when it is from the Nix store (the package's `rex` argument, the
  flake's `rex` input), which the box sees, and a copy of the host's otherwise; `~/.local/state/claude-box/ssh/config` makes every box
  the ssh host `<box>.claude-box`; the box is added to the user's Rex hosts; and Claude Code is started
  with `rex -S <box> new ... -- claude-box-enter`. Rex starts its server in the box on first contact.
  The transient unit `claude-box-<box>-rex` (an `ssh -N -L`, bound to the VM's unit) forwards the
  server's socket to `$XDG_RUNTIME_DIR/claude-box/rex/<box>.sock`.
  Such a session has no launcher on the host, so `claude-box sessions` does not list it.

Environment resolution for `claude-box run <name>`: the flake in `$PWD` (only if its `flake.nix`
mentions `claudeBoxes`), then `$CLAUDE_BOX_FLAKE` or `~/.config/claude-box`, then the flake the command
was built from. `<flake>#<name>` and the store path of a built box are taken as given.

## The Restate service

`service/` binds five things to one endpoint. It listens on loopback port 9081; `CLAUDE_BOX_LISTEN` is
another port, or `host:port`. It must run on the machine that has the boxes, as their owner, with
`claude`, `nix` and `systemctl` on its PATH.

**`ClaudeBox`**, a virtual object keyed by box name. Restate runs its exclusive handlers one at a time,
so a box takes one prompt at a time and later ones wait in line; the object remembers the box's
environment, directory and conversation.

| Handler | Input | Does |
|---|---|---|
| `up` | `{ env, dir, backend?, inside? }` | make and start the box for that directory; safe to repeat |
| `prompt` | `{ prompt, sessionId?, newSession?, model?, allowedTools?, claudeArgs? }` | one turn of Claude Code in the box, continuing its conversation; returns `{ result, sessionId, isError, costUsd, durationMs, turns }` |
| `exec` (shared) | `{ command }` | a shell command in the box, without waiting for a prompt in progress |
| `status` (shared) | | what the object remembers and whether the VM runs |
| `stop` | | stop the VM; `up` starts it again |
| `remove` | | delete the box and forget it |

A prompt whose endpoint process dies in the middle is run again from the start when Restate retries
it; one that finished is never run twice. There is no cancel for a running prompt.

**`Workspace`**, an object per attempt: a private clone of a repository on the branch `cb/<key>`;
`snapshot` commits what changed (`git add -A`, so the repository's `.gitignore` decides what that is)
and fetches the branch back into the repository.

**`Patterns`**, a service of steps that take a task as data: `attempt` (one agent, one environment, one
workspace), `more` (another turn of it), `race` (several environments at once), `verify` (a check
command on a commit, in a box that saw nothing of the attempt), `judge` (a fresh agent chooses by a
rubric, in a namespace box), `discard`.

**`Solve`**, a workflow composed of them: race, verify each, judge those that pass, and when none does,
park on an awakeable until a person answers with guidance or `stop`. `Solve/<key>/question` shows what
it is parked on. Only the first attempt gets the guidance.

```sh
curl -X POST <restate-ingress>/Solve/fix-median/run -H 'content-type: application/json' -d '{
  "task": { "prompt": "cargo test fails. Fix the bug; do not change the tests.", "repo": "/home/me/project" },
  "envs": ["default", "postgres"], "check": "cargo test -q", "checkBackend": "namespace" }'
```

**`BoxLog`**, an object per box that takes what the box reports; `list` shows it while a prompt runs.

### Calling back from a box

When claude-box knows a Restate ingress (`programs.claude-box.restate.ingress` or
`$CLAUDE_BOX_RESTATE_INGRESS`, with `restate.caFile` or `$CLAUDE_BOX_RESTATE_CA` for a private CA), every
box it makes has two commands:

```sh
claude-box-call [-k <key>] [--send] <path> [<json> | -]     # POST to <ingress>/<path>
claude-box-report <message>                                  # a line in BoxLog/<this box>
```

Each call carries an `idempotency-key` header. Restate runs a handler once per key and answers a repeat
with the first result, so a command an agent runs twice has its effect once. Without `-k` the key is the
box, the path and the body, so an identical report sent again within Restate's retention is dropped.
`claude-box-call restate/awakeables/<id>/resolve '{"answer":"..."}'` answers a parked workflow from
inside a box. A loopback ingress is rewritten to `10.0.2.2` for VM boxes. Agents are told about
`claude-box-report` when an ingress is set.

## kache

With kache on the host, a box gets the host's kache store read-only at `/kache-host`, the host's kache
binaries at `/kache/bin` (copied to `~/.local/state/claude-box/kache/bin` unless they are store paths),
the rustup directory read-only under its host path, and `~/.local/state/claude-box/kache/remote` as a
filesystem remote that every box publishes to (`box.kachePublish = false` turns that off).

Boxes and the host set `remote_key_listing = false`: with listing on, kache works from a list of the
remote that it reads once a minute and misses what was published since. Boxes set
`CARGO_TERM_HYPERLINKS=true`: on a nightly toolchain cargo passes rustc a flag for it that kache keys
on, and a terminal on the host has it set.

## Tests

`nix flake check` runs:

- `box`: boots a box inside the build sandbox with nothing but its runner, and checks the shares, the
  layering of environment, dev shell and project settings, and a clean shutdown. Needs the `kvm`
  system feature.
- `host`: a NixOS machine with the home-manager module where `claude-box` makes a box, as a VM inside
  that VM and as a namespace, for a user whose id is not 1000, with the host's nix daemon. Needs
  nested KVM.

Not covered by them: Claude Code itself, kache, the overlay store, and the Restate service.

## Working on it

A checkout runs as it is: `./claude-box run default` uses the flake beside it and the host's programs.
New files must be `git add`ed before the flake sees them. In `service/`: `npm install`, `npm run typecheck`,
`npm run dev`; after changing dependencies, update `npmDepsHash` in `nix/service.nix`.
