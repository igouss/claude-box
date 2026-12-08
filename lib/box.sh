# A box at run time: finding it, reaching it over ssh or as a namespace, building its environment and
# starting its VM. Sourced by claude-box.

# here <name>: a box's name, or an environment's, which then means its box for this directory
here() {
  local n=${1-}
  [[ -z $n || -e $root/$n/box.json ]] || n=$n-$(printf %s "${PWD##*/}" | tr -c 'A-Za-z0-9_.-' -)
  [[ -e $root/$n/box.json ]] && echo "$n" || echo "${1-}"
}
box() {
  local n; n=$(here "${1-}")
  [[ $n =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ && -e $root/$n/box.json ]] || die "no box named '${1-}'; see claude-box list"
  s=$root/$n
}
# facts <state>: the box's env, dir and work, and where its environment is from
facts() {
  local f; mapfile -t f < <(jq -r '.env, .dir, .work, .flake // "", .attr // "", .backend // "vm", .inside // false' "$1/box.json")
  env=${f[0]} dir=${f[1]} work=${f[2]} flake=${f[3]} attr=${f[4]} backend=${f[5]} inside=${f[6]}
}

# Run files are <box>/run/<launcher pid> holding the session id; one whose launcher died is dropped.
runs() {
  local f
  for f in "$root"/${1:-*}/run/*; do
    [[ -e $f ]] || continue
    if kill -0 "${f##*/}" 2>/dev/null; then echo "$f"; else rm -f "$f"; fi
  done
}

# ssh_box <state> ...: ssh arrives at a socket of the VM, so no port is taken. The guest's host keys
# are new at every boot, so they are not remembered. One connection per box is kept open and shared,
# which leaves a command about 20 ms of ssh.
ssh_box() {
  local name=${1##*/}; shift
  ssh -F none -i "$root/ssh/id" -o ProxyCommand="socat - UNIX-CONNECT:$rt/$name.ssh" \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o ControlMaster=auto -o ControlPath="$rt/$name.ctl" -o ControlPersist=120 box@box "$@"
}

# in_box <state> <-t|-T> <shell text>: run it in the box, in the environment's and then the project's
# settings, in the box's view of $PWD. Needs facts.
in_box() {
  local wd=$PWD
  [[ $PWD/ == "$dir"/* ]] && wd=$work${PWD#"$dir"}
  if [[ $backend == namespace ]]; then "$1/runner/bin/claude-box-ns" "$1/box.json" "$wd" "$3"
  else ssh_box "$1" "$2" "/run/current-system/sw/bin/claude-box-enter $(printf %q "$wd") $(printf %q "$3")"
  fi
}

box_exec() {
  local cmd=$1 s=${CLAUDE_BOX_STATE:?} rc cwd p env dir work flake attr backend inside
  # The session id changes on /clear and /resume; the launcher reads the last one back on exit.
  [[ -n ${CLAUDE_CODE_SESSION_ID-} && -e ${CLAUDE_BOX_RUN-} ]] && echo "$CLAUDE_CODE_SESSION_ID" > "$CLAUDE_BOX_RUN"
  # Hooks come through the prefix too and name host paths, so they stay on the host.
  # A Bash tool command is the one that ends by recording its cwd in Claude Code's tmpdir.
  [[ $cmd == *"pwd -P >| "*-cwd ]] || exec bash -c "$cmd"
  facts "$s"
  in_box "$s" -T "exec bash -c $(printf %q "$cmd")"; rc=$?
  # The command recorded its cwd as the box sees it; Claude Code starts the next one there on the host.
  cwd=${cmd##*pwd -P >| }
  if [[ -f $cwd ]]; then
    p=$(<"$cwd"); [[ $p/ == "$work"/* ]] && echo "$dir${p#"$work"}" > "$cwd"
  fi
  exit $rc
}

# resolve <env>: which flake has the environment. Sets flake (empty for a built box) and attr.
resolve() {
  local f
  if [[ $1 == /nix/store/* ]]; then flake= attr=$1; return; fi
  if [[ $1 == *'#'* ]]; then flake=${1%%#*} attr=${1#*#}; return; fi
  [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || usage
  attr=$1
  for f in "$PWD" "$user_flake" "path:$builtin_flake"; do
    [[ $f == path:* || -e $f/flake.nix ]] || continue
    # Reading a flake only to learn that it has no boxes costs seconds, so look first.
    [[ $f == path:* ]] || grep -qs claudeBoxes "$f/flake.nix" || continue
    [[ $(nix eval "$f#claudeBoxes.$system" --apply "b: b ? \"$attr\"" 2>/dev/null) == true ]] && { flake=$f; return; }
  done
  die "no environment '$1': claudeBoxes.$system.$1 is in none of $PWD, $user_flake, $builtin_flake"
}

# The project's own dev environment is resolved on the host, so the host's store and caches serve it;
# the box sources the result over what its environment gives. devenv's gc roots and the profile keep
# the store paths from being collected. A project whose flake declares the box has said what it wants.
project_env() {
  local s=$1 out=$1/io/env.sh tc
  if [[ $flake == "$dir" ]]; then :
  elif [[ -e $dir/devenv.nix ]]; then (cd "$dir" && devenv print-dev-env)
  elif [[ -e $dir/flake.nix ]]; then nix print-dev-env --profile "$s/devshell" "$dir"
  elif [[ -e $dir/shell.nix ]]; then nix print-dev-env --profile "$s/devshell" -f "$dir/shell.nix"
  fi > "$out.new" || die "the project's dev environment did not evaluate"
  # The host's kache store holds what the host's toolchain built, so the box compiles with the same
  # one, after any cargo the environment or the project brings.
  if kache_host && tc=$(cd "$dir" && rustup which rustc 2>/dev/null); then echo "export PATH=\$PATH:${tc%/*}" >> "$out.new"; fi
  mv "$out.new" "$out"
}

build() {
  if [[ -n $flake ]]; then nix build "$flake#claudeBoxes.$system.$attr" --out-link "$1/runner"
  else nix build "$attr" --out-link "$1/runner"
  fi || die "the box ${1##*/} did not build"
}

# Start the box's VM unless it runs. Nix decides whether there is anything to build; runner is the
# gc root of what the box runs. Its console is in the unit's journal, and it outlives the session.
vm_up() {
  local s=$1 name=${1##*/} unit=claude-box-${1##*/} i
  # A namespace box has nothing to keep running: every command makes its own.
  if [[ $backend == namespace ]]; then [[ -e $s/runner && -z ${2-} ]] || build "$s"; return; fi
  systemctl --user is-active --quiet "$unit" && return
  build "$s"
  mkdir -p "$rt" || die "no runtime directory"
  systemctl --user stop "claude-box@$name" 2>/dev/null    # a box of the version before this one
  systemctl --user reset-failed "$unit" 2>/dev/null
  # ExecStop: a clean shutdown of the guest, which may hold a nix store of its own in a disk image.
  systemd-run --user --quiet --collect --unit "$unit" --description "claude-box microVM $name" \
    --working-directory "$s" -p ExecStop="-$s/runner/bin/claude-box-vm-stop" -p TimeoutStopSec=45 \
    "$s/runner/bin/claude-box-vm" "$s/box.json" || die "the VM for $name did not start"
  for ((i = 0; i < 240; i++)); do
    # A try that arrives before the guest listens would wait for it on its own, for much longer.
    ssh_box "$s" -o ConnectTimeout=1 -T true 2>/dev/null && return
    systemctl --user is-active --quiet "$unit" || break
    sleep 0.25
  done
  die "the VM for $name did not come up; see journalctl --user -u $unit"
}

# The host's kache store can serve a box: kache reads a second store that is mounted read-only.
kache_store=${KACHE_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/kache}
status() {
  if [[ $(jq -r '.backend // "vm"' "$1/box.json") == namespace ]]; then echo namespace
  else systemctl --user is-active "claude-box-${1##*/}" 2>/dev/null | sed 's/^active$/running/; s/^inactive$/stopped/'
  fi
}

# box_name <env>: the box of that environment for $PWD
box_name() {
  local e=${1-}
  [[ -n $e ]] || usage
  e=${e##*#}; [[ $e == /nix/store/* ]] && e=box
  name=${CLAUDE_BOX_NAME:-$e-$(printf %s "${PWD##*/}" | tr -c 'A-Za-z0-9_.-' -)}
  [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "'$name' is not a box name"
}
