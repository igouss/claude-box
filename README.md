# claude-box

Run Claude Code as usual, but have every shell command it runs happen inside a disposable Linux VM
instead of on your machine.

You keep the normal Claude Code window on your computer. Its file tools still edit your project
directly. Only the Bash tool is redirected: commands run in a small NixOS virtual machine (a *box*)
that sees your project at `/work/<directory name>`. What is installed in that machine is described
in a short Nix file, so you can have one box with Postgres, another with a different compiler, and
start either in seconds.

## What you need

- Linux on x86_64 with KVM (`ls /dev/kvm` should show a file)
- [Nix](https://nixos.org/download) with flakes enabled
- [Claude Code](https://claude.com/claude-code), already logged in
- systemd user services, which every mainstream desktop Linux has

Nothing needs root.

## Try it

```sh
cd ~/some/project
nix run github:igouss/claude-box -- run default
```

The first start downloads a NixOS guest, about 500 MB. After that a box is up in about 10 seconds, and
a box that is already running is reused at once.

Claude Code opens as normal. Ask it to run `hostname` and you will see the box's name, not your machine's.

## Install

With [home-manager](https://github.com/nix-community/home-manager):

```nix
{
  inputs.claude-box.url = "github:igouss/claude-box";

  # in your home configuration's modules:
  #   claude-box.homeManagerModules.default
  programs.claude-box.enable = true;
}
```

Without it:

```sh
nix profile install github:igouss/claude-box
```

Either way you get the `claude-box` command.

## Everyday use

```sh
claude-box run default                 # Claude Code in this directory, Bash in the box
claude-box run default --inside        # all of Claude Code in the box, file tools too
claude-box run default --rex           # the same, in a Rex session inside the box
claude-box run default <session-id>    # pick a conversation back up
claude-box list                        # your boxes and whether they are running
claude-box shell <box>                 # a terminal inside a box
claude-box shell <box> cargo test      # one command inside a box
claude-box stop <box>                  # shut the VM down; its files stay
claude-box rm <box>                    # delete the box
```

A box is named after the environment and the directory, such as `default-myproject`. Inside that
directory the environment's name is enough: `claude-box stop default`. When you leave
Claude Code, the session id is printed so you can resume later. The box keeps running between
sessions until you stop it or reboot.

Anything after the environment name is passed to `claude`, so `claude-box run default --model opus` and
`claude-box run default -p "run the tests"` work as you would expect.

### Running all of Claude Code in the box

By default only the Bash tool runs in the box; Read, Edit, Write and the other file tools act on your
machine. To put everything in the box:

```sh
claude-box run default --inside        # or CLAUDE_BOX_INSIDE=1
```

Claude Code itself then runs in the box and only its window is on your machine. Its file tools see
the box's files: your project (under the same path as on your machine) and nothing else of yours.
It uses your installed Claude Code and your login, settings and conversations, so the box does see
your `~/.claude` directory.

Things that live on your machine are not there: hooks, MCP servers and status-line scripts that call
programs the environment does not have will fail, and so will pasting images or opening your editor.
A box that has run Claude Code on your machine is restarted when you first ask for `--inside`, and
keeps running it inside from then on; `claude-box rm` the box to go back.

### In a Rex session inside the box

If you use the Rex multiplexer, `claude-box run default --rex` starts Claude Code in a session of a
Rex server that runs inside the box, and returns at once. The box is added to your Rex hosts under
its name, so a Rex client shows the session, and it keeps running when no client is connected:

```sh
rex -S default-myproject ls            # the sessions in the box
rex -S default-myproject capture -s claude-1a2b3c4d --trim
```

Rex reaches the box through ssh, as the host `<box>.claude-box`. For that, put this line at the top of
`~/.ssh/config` once: `Include ~/.local/state/claude-box/ssh/config`. After it, `ssh <box>.claude-box`
works too. A client on another device needs its own way to that ssh host.

The box's Rex server is also a socket on your machine, `$XDG_RUNTIME_DIR/claude-box/rex/<box>.sock`, for
clients that take one: `rex -S unix://<that path> ls`, or an unofficial Linux client such as Rex Rune
with `--endpoint unix://<that path>`. The socket is there after `claude-box run <env> --rex` or
`claude-box up <env> --rex`, until the box stops.

With home-manager, `programs.claude-box.rex.enable = true` makes claude-box use the Rex multiplexer
from Nix (Superlogical's own flake of its release binary, the stable channel), on your machine's side
and in the boxes; without it, claude-box uses the `rex` on your PATH and copies it into a box.

`programs.claude-box.rex.client.enable = true` installs `rex-rune-sandboxed`, which
runs Rex Rune in a bubblewrap sandbox that reaches those sockets and nothing else of yours:
`rex-rune-sandboxed <box>`. It runs the Rex Rune you installed in `~/.local/bin`, or the package you
set as `rex.client.package`. If home-manager manages your ssh configuration (`programs.ssh.enable`),
the `Include` line above is added for you.

### What is shared with your machine

- **Your project**, read-write. A file changed in the box is changed on your disk, and the other way round.
- **The Nix store.** The box uses the packages already on your machine instead of downloading its own.
- **A home directory per box**, kept in `~/.local/state/claude-box/<box>/home`, so shell history and
  tool caches survive restarts.

Your real home directory, your ssh keys and your other projects are not visible in the box.

## Environments

An environment says what is in the box. `default` comes with claude-box and has git, a C compiler,
curl, jq, ripgrep and make.

To make your own, put a flake in `~/.config/claude-box`:

```nix
{
  inputs.claude-box.url = "github:igouss/claude-box";

  outputs = { claude-box, ... }: {
    claudeBoxes.x86_64-linux.postgres = claude-box.lib.mkBox {
      modules = [
        claude-box.nixosModules.default        # start from the default tools
        ({ pkgs, ... }: {
          environment.systemPackages = [ pkgs.nodejs ];
          services.postgresql.enable = true;
          environment.variables.DATABASE_URL = "postgres:///postgres";
          microvm.mem = 4096;                  # MiB of memory
        })
      ];
    };
  };
}
```

Then `claude-box run postgres`. Run `claude-box envs` to see the names available. Anything NixOS can
configure can go in an environment; after you edit one, the box is rebuilt the next time it starts.

A few extra options exist for boxes:

| Option | What it does |
|---|---|
| `box.files."path".text` or `.source` | put a file in the box user's home |
| `box.mounts = [ { source; target; readOnly; } ]` | share another directory of your machine |
| `box.store = "overlay"` | keep what the box builds with Nix inside the box (see below) |
| `microvm.vcpu`, `microvm.mem` | CPUs and memory; the defaults are 4 and 8192 MiB |

### A box that belongs to a project

If a project should always get the same box, declare it in the project's own flake:

```sh
cd ~/some/project
nix flake init -t github:igouss/claude-box
```

This writes a `flake.nix` with a box that starts every command in the project's dev shell.
`claude-box run default` in that directory then uses it.

If a project has a `devenv.nix`, `flake.nix` or `shell.nix` but declares no box, its dev environment is
still applied on top of whichever environment you start.

### A lighter box, without a VM

```sh
CLAUDE_BOX_BACKEND=namespace claude-box up default
```

This makes the box a Linux namespace on your own kernel instead of a VM. Commands start in a fraction
of a second and the box uses no memory while idle. Services in the environment (such as Postgres)
do not run, and the separation from your machine is weaker. It is a good fit for quick checks.

## Sharing caches with your machine

**Nix.** By default a box uses your machine's Nix daemon, so anything it builds or downloads is
available to your machine and every other box. That also means a box can ask your machine to build
anything. Set `box.store = "overlay"` in an environment to give the box a private layer instead: it
still reads what you have, but what it builds stays inside it.

**Rust builds with kache.** If you use kache, boxes read your
compile cache and publish what they compile for other boxes. To let your machine use those results
too, set `programs.claude-box.kache.remote = true` in home-manager.

## Driving boxes from Restate

claude-box includes a [Restate](https://restate.dev) service, for running agents in boxes from
workflows instead of from a terminal: send a prompt to a box over HTTP, race one task across several
environments, check each result in a clean box, and wait for a person when nothing passes.

```sh
nix run github:igouss/claude-box#service        # or programs.claude-box.service.enable = true
curl -X POST <restate-admin>/deployments -H 'content-type: application/json' \
     -d '{"uri":"http://<this host>:9081/","force":true}'

curl -X POST <restate-ingress>/ClaudeBox/my-box/up -H 'content-type: application/json' \
     -d '{"env":"default","dir":"/home/me/project"}'
curl -X POST <restate-ingress>/ClaudeBox/my-box/prompt -H 'content-type: application/json' \
     -d '{"prompt":"run the tests and fix what fails"}'
```

The service runs commands and agents for anyone who can reach it or the Restate ingress in front of
it, so only expose it where you trust the callers. The handlers, the workflow building blocks and
how a box can call back to Restate are described in [DEVELOPMENT.md](DEVELOPMENT.md).

## When something goes wrong

- **The box does not come up.** Its console is in the journal: `journalctl --user -u claude-box-<box>`.
- **"no environment '<name>'".** `claude-box envs` lists what exists and which flake each comes from.
- **A box hangs right at boot with `microvm.mem = 2048`.** That exact amount does not work; use another.
- **`/dev/kvm` is missing or not writable.** Enable virtualization in the firmware and make sure your
  user may use KVM.
- **Start over.** `claude-box rm -f <box>` deletes a box and its home; the next `run` makes a fresh one.

## How safe is it

A box protects your machine from accidents: a stray `rm -rf` or a bad install script stays inside it.
It is not a security boundary against a determined attacker. Your project directory is writable from
the box, the box has internet access, and with the default settings it can use your Nix daemon.
