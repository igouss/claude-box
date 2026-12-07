# claude-box

Claude Code stays on the host as the TUI and harness; its Bash tool runs inside a NixOS microVM (a *box*).
Each box is built from an *environment*, a NixOS module in `envs/`, so the tools, variables and files an
agent works with are code, and several environments can run against the same project side by side.

Claude Code hands every shell command to `CLAUDE_CODE_SHELL_PREFIX`. That is `claude-box-exec`, which
carries the command into the box over a shared ssh connection (about 20 ms per command). The file tools
keep running on the host, on the same files: the project is shared into the box with virtiofs at
`/work/<directory name>`.

## Requirements

Linux with KVM, Nix with flakes, systemd user units, `jq`, `ssh`, `uuidgen` and Claude Code.
Nothing needs root. x86_64 only as written.

## Install

```sh
git clone https://github.com/igouss/claude-box ~/.config/claude-box
ln -s ~/.config/claude-box/claude-box ~/.local/bin/claude-box
```

The script finds the flake beside itself, so the directory can live anywhere.

## Use

```sh
cd ~/some/project
claude-box run default                 # Claude Code, with Bash in the box default-project
claude-box run default <session-id>    # resume that session in that box
claude-box run default --json          # stream-json in and out
claude-box up default                  # only make and start the box
claude-box list | sessions | inspect <box> | shell <box> [cmd] | stop <box> | rm [-f] <box>
```

The first box downloads a NixOS guest (about 500 MB); later ones build in seconds and boot in about 8 s.
A box's VM is the user unit `claude-box@<box>`, so `systemctl --user` and `journalctl --user -u` work on it.

## Environments

`envs/<name>.nix`, or `envs/<name>/default.nix` with files beside it. Anything NixOS can configure is
available; `box.nix` adds a few options:

```nix
{ pkgs, ... }: {
  imports = [ ../default.nix ];
  environment.systemPackages = [ pkgs.postgresql ];
  environment.variables.EXAMPLE = "seen by every command";
  box.files."notes/readme.txt".source = ./readme.txt;       # into the box user's home
  box.files.".config/tool/config.toml".text = "x = 1";
  box.mounts = [ { source = "/home/me/data"; target = "/data"; readOnly = true; } ];
  box.store = "overlay";    # or "host"
  microvm.mem = 4096;
}
```

`claude-box run <name>` uses the box `<name>-<directory name>`. An edited environment is rebuilt at
the box's next start.

A project's own `devenv.nix`, `flake.nix` or `shell.nix` is resolved on the host and laid over the
environment.

## The Nix store

Every box reads the host's `/nix/store`, so nothing is copied into an image. For nix commands inside a box:

- `box.store = "overlay"` (default): the box has its own daemon and a writable layer over the host's
  store. What it builds stays in the box; it fetches only what the host lacks.
- `box.store = "host"`: the box talks to the host's daemon, and what it builds lands in the host's
  store. A box in this mode can make the host build anything.

## kache

With kache on the host, a box compiles through it with the host's rustup toolchain and reads the
host's cache read-only.

## Isolation

A box is a convenience boundary, not a hardened one: the project directory is shared read-write, the guest
has outbound network, and `box.store = "host"` gives it the host's nix daemon.
