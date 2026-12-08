# Making a box: what it shares with this machine (the project, kache, Claude Code, Rex), written as
# its facts. Sourced by claude-box.

kache_host() { command -v kache kache-engine >/dev/null && [[ -e $kache_store/index.db ]]; }

# The box runs the host's own kache, so reader and writer of that store are one version. Renamed into
# place, since a box may be running the old one.
kache_bin() {
  local b
  mkdir -p "$root/kache/bin" || return
  for b in kache kache-engine; do
    cmp -s "$(command -v $b)" "$root/kache/bin/$b" && continue
    cp "$(command -v $b)" "$root/kache/bin/.$b" && mv "$root/kache/bin/.$b" "$root/kache/bin/$b" || return
  done
}

# The Claude Code program itself, past the wrapper scripts that start it: the box runs that file.
claude_bin() {
  local c
  for c in "${CLAUDE_BOX_CLAUDE_BIN-}" $(type -aP claude) /usr/lib/claude-code/claude "$HOME"/.local/share/claude/versions/*; do
    [[ -f $c ]] || continue
    c=$(readlink -f "$c")
    [[ $(head -c 4 "$c" | tr -d '\0') == $'\x7fELF' ]] && { echo "$c"; return; }
  done
  return 1
}

# box_up <env> <state>: write the box's facts, the only part of a box that is not in a flake, and start it
box_up() {
  local s=$2 name=${2##*/} kache=null restate=null shares links want=${inside:-${CLAUDE_BOX_INSIDE:+true}} bin= config
  if [[ -e $s/box.json ]]; then
    facts "$s"
    [[ $dir == "$PWD" ]] || die "$name belongs to $dir; cd there, or set CLAUDE_BOX_NAME"
    [[ $env == "$1" ]] || die "$name was made from the environment $env, not $1; remove it or set CLAUDE_BOX_NAME"
    if [[ -n $want && $want != "$inside" ]]; then
      # Asked to run Claude Code inside a box that has had it on the host: the same box, started
      # again with the other shares. Its home stays.
      [[ -z $(runs "$name") ]] || die "$name has running sessions; end them (claude-box stop $name) to run Claude Code inside it"
      systemctl --user stop "claude-box-$name" 2>/dev/null
      rm -f "$rt/$name.ssh" "$rt/$name.ctl"
      inside=$want
    fi
  else
    backend=${CLAUDE_BOX_BACKEND:-vm}
    [[ $backend == vm || $backend == namespace ]] || die "CLAUDE_BOX_BACKEND is vm or namespace"
    inside=${want:-false}
  fi
  mkdir -p "$s"/{io/tmp,home,run} || die "no state directory"
  [[ -e $root/ssh/id ]] || { mkdir -p "$root/ssh" && ssh-keygen -q -t ed25519 -N '' -C claude-box -f "$root/ssh/id"; } || die "no ssh key"
  dir=$PWD work=/work/${PWD##*/} env=$1
  # Claude Code's file tools change the project on the host between commands, so the guest must not
  # trust what it remembers of it. Its scratch directory keeps the host's path.
  shares=$(jq -n --arg dir "$dir" --arg work "$work" --arg io "$s/io" --arg home "$s/home" '[
    { tag: "project", source: $dir, target: $work, cache: "never" },
    { tag: "io", source: $io, target: $io },
    { tag: "home", source: $home, target: "/home/box" } ]')
  # Claude Code knows the project by its host path, so that path leads to the mount.
  links=$(jq -n --arg dir "$dir" --arg work "$work" '[ { path: $dir, target: $work } ]')
  if [[ $inside == true ]]; then
    # Claude Code itself runs in the box, file tools and all. It knows a project by its path, so the
    # project keeps the host's path there, and conversations and memory are the same on both sides.
    # It brings the host's program, login, settings and sessions: the box user's ~/.claude is the host's.
    bin=$(claude_bin) || die "no Claude Code program found; set CLAUDE_BOX_CLAUDE_BIN to it"
    config=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
    [[ -d $config ]] || die "no Claude Code configuration at $config; run claude once on the host"
    [[ -e $s/home/.claude.json ]] || cp "$(if [[ -n ${CLAUDE_CONFIG_DIR-} ]]; then echo "$config/.claude.json"; else echo "$HOME/.claude.json"; fi)" "$s/home/.claude.json" 2>/dev/null
    # The box is the place to run this project, so Claude Code is not to ask there whether to trust
    # it. This is the box's own copy of that file.
    [[ -s $s/home/.claude.json ]] || echo '{}' > "$s/home/.claude.json"
    jq --arg dir "$dir" '.projects[$dir].hasTrustDialogAccepted = true' "$s/home/.claude.json" > "$s/home/.claude.json.new" \
      && mv "$s/home/.claude.json.new" "$s/home/.claude.json" || die "could not prepare Claude Code's configuration for the box"
    shares=$(jq --arg dir "$dir" --arg config "$config" '(.[] | select(.tag == "project")).target = $dir
      | . + [ { tag: "claude-config", source: $config, target: "/home/box/.claude" } ]' <<<"$shares")
    links=$(jq -n --arg dir "$dir" --arg work "$work" --arg config "$config" '[ { path: $work, target: $dir }, { path: $config, target: "/home/box/.claude" } ]')
    work=$dir
    if [[ $bin == /nix/store/* ]]; then links=$(jq --arg bin "$bin" '. + [ { path: "/opt/claude/claude", target: $bin } ]' <<<"$links")
    else shares=$(jq --arg bin "${bin%/*}" '. + [ { tag: "claude-bin", source: $bin, target: "/opt/claude", readOnly: true } ]' <<<"$shares")
    fi
  fi
  if kache_host; then
    # The host's compiler cache, read-only, and where boxes publish: kache writes a remote by rename,
    # so several boxes and the host may share it, which its store, a database, does not allow. The
    # same path everywhere, as kache asks.
    mkdir -p "$root/kache/remote" || die "no directory for what boxes publish to kache"
    kache=$(jq -n --arg remote "$root/kache/remote" '{$remote}')
    shares=$(jq --arg store "$kache_store" --arg remote "$root/kache/remote" '. + [
      { tag: "kache-store", source: $store, target: "/kache-host", readOnly: true },
      { tag: "kache-remote", source: $remote, target: $remote } ]' <<<"$shares")
    if [[ $(readlink -f "$(command -v kache)") == /nix/store/* ]]; then
      # A kache from the store is in the box already.
      links=$(jq --arg k "$(readlink -f "$(command -v kache)")" --arg e "$(readlink -f "$(command -v kache-engine)")" \
        '. + [ { path: "/kache/bin/kache", target: $k }, { path: "/kache/bin/kache-engine", target: $e } ]' <<<"$links")
    else
      kache_bin || die "could not copy kache for the box"
      shares=$(jq --arg bin "$root/kache/bin" '. + [ { tag: "kache-bin", source: $bin, target: "/kache/bin", readOnly: true } ]' <<<"$shares")
    fi
    # The toolchains the host's cache was written for.
    [[ ! -d $HOME/.rustup ]] || shares=$(jq --arg r "$HOME/.rustup" '. + [ { tag: "rustup", source: $r, target: $r, readOnly: true } ]' <<<"$shares")
  fi
  if [[ -n $restate_ingress ]]; then
    # The host's own loopback is 10.0.2.2 from inside a box.
    restate=$(jq -n --arg ingress "$restate_ingress" --rawfile ca "${restate_ca:-/dev/null}" \
      '{ hostIngress: $ingress, ingress: ($ingress | sub("//(localhost|127\\.0\\.0\\.1)(?<rest>[:/]|$)"; "//10.0.2.2\(.rest)")), ca: (if $ca == "" then null else $ca end) }') \
      || die "could not read the Restate CA $restate_ca"
  fi
  resolve "$1"
  # dirs: a dev environment resolved on the host keeps state under the host's home; in the box that is scratch space.
  jq -n --arg name "$name" --arg env "$1" --arg backend "$backend" --argjson inside "$inside" --arg claude "/opt/claude/${bin##*/}" --arg flake "$flake" --arg attr "$attr" --arg key "$(<"$root/ssh/id.pub")" \
    --arg ssh "$rt/$name.ssh" --arg dir "$dir" --arg work "$work" --arg io "$s/io" --arg home "$HOME" \
    --arg nixStore "$(command -v nix-store)" --argjson kache "$kache" --argjson restate "$restate" --argjson shares "$shares" --argjson links "$links" \
    '{$name, $env, $backend, $inside, $claude, $flake, $attr, $key, $ssh, $dir, $work, $io, $nixStore, $kache, $restate, $shares, dirs: [$home], $links}' > "$s/box.json.new" \
    && mv "$s/box.json.new" "$s/box.json" || die "no box.json"
  project_env "$s"
  vm_up "$s" build
}

# rex_host <state>: make the box a host of the Rex multiplexer. Rex reaches a server through ssh and
# runs the rex it finds there, so the box user gets this machine's rex in its home, every box becomes the
# ssh host <box>.claude-box, and the box is added to the user's Rex hosts under its name.
rex_host() {
  local name=${1##*/} bin
  [[ $backend == vm ]] || die "a namespace box runs no Rex server; make the box a VM"
  bin=$(command -v rex) && bin=$(readlink -f "$bin") && [[ -f $bin ]] || die "no rex on this machine"
  mkdir -p "$1/home/.local/bin" || die "no place for rex in the box"
  if [[ $bin == /nix/store/* ]]; then
    # A rex from the store is in the box already.
    [[ $(readlink "$1/home/.local/bin/rex") == "$bin" ]] || ln -sfn "$bin" "$1/home/.local/bin/rex" || die "could not link rex for the box"
  else
    cmp -s "$bin" "$1/home/.local/bin/rex" \
      || { cp --reflink=auto "$bin" "$1/home/.local/bin/.rex" && mv "$1/home/.local/bin/.rex" "$1/home/.local/bin/rex"; } || die "could not copy rex for the box"
  fi
  printf '%s\n' "# Written by claude-box: every box is the ssh host <box>.claude-box." 'Host *.claude-box' \
    "    User box" "    IdentityFile $root/ssh/id" "    IdentitiesOnly yes" "    StrictHostKeyChecking no" \
    "    UserKnownHostsFile /dev/null" "    LogLevel ERROR" \
    "    ProxyCommand sh -c 'h=%n; exec $(command -v socat) - \"UNIX-CONNECT:$rt/\${h%%.*}.ssh\"'" > "$root/ssh/config" || die "could not write $root/ssh/config"
  [[ $(ssh -G "$name.claude-box" 2>/dev/null) == *"UNIX-CONNECT:$rt/"* ]] \
    || die "ssh does not know the boxes; put this line at the top of ~/.ssh/config: Include $root/ssh/config"
  rex hosts list 2>/dev/null | awk '{ print $1 }' | grep -qxF -- "$name" \
    || rex hosts add "$name" "ssh://$name.claude-box" >/dev/null || die "could not add $name to your Rex hosts"
  # The server's socket on this machine too, for a client that takes a socket and not an ssh host.
  # Asking the server anything starts it; the forward ends with the VM.
  systemctl --user is-active --quiet "claude-box-$name-rex" && return
  rex -S "$name" ls >/dev/null 2>&1 || die "the Rex server in $name does not answer"
  mkdir -p "$rt/rex" && rm -f "$rt/rex/$name.sock"
  systemd-run --user --quiet --collect --unit "claude-box-$name-rex" --description "Rex socket of the box $name" \
    -p BindsTo="claude-box-$name.service" -p After="claude-box-$name.service" -p Restart=on-failure \
    "$(command -v ssh)" -F none -i "$root/ssh/id" -o ProxyCommand="$(command -v socat) - UNIX-CONNECT:$rt/$name.ssh" \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ExitOnForwardFailure=yes \
    -o StreamLocalBindUnlink=yes -o ServerAliveInterval=15 -N -L "$rt/rex/$name.sock:/run/user/1000/rex/server.sock" box@box \
    || die "could not forward the Rex socket of $name"
}
