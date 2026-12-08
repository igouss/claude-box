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

# box_up <env> <state>: write the box's facts, the only part of a box that is not in a flake, and start it
box_up() {
  local s=$2 name=${2##*/} kache=null restate=null shares links
  if [[ -e $s/box.json ]]; then
    facts "$s"
    [[ $dir == "$PWD" ]] || die "$name belongs to $dir; cd there, or set CLAUDE_BOX_NAME"
    [[ $env == "$1" ]] || die "$name was made from the environment $env, not $1; remove it or set CLAUDE_BOX_NAME"
  else
    backend=${CLAUDE_BOX_BACKEND:-vm}
    [[ $backend == vm || $backend == namespace ]] || die "CLAUDE_BOX_BACKEND is vm or namespace"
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
  jq -n --arg name "$name" --arg env "$1" --arg backend "$backend" --arg flake "$flake" --arg attr "$attr" --arg key "$(<"$root/ssh/id.pub")" \
    --arg ssh "$rt/$name.ssh" --arg dir "$dir" --arg work "$work" --arg io "$s/io" --arg home "$HOME" \
    --arg nixStore "$(command -v nix-store)" --argjson kache "$kache" --argjson restate "$restate" --argjson shares "$shares" --argjson links "$links" \
    '{$name, $env, $backend, $flake, $attr, $key, $ssh, $dir, $work, $io, $nixStore, $kache, $restate, $shares, dirs: [$home], $links}' > "$s/box.json.new" \
    && mv "$s/box.json.new" "$s/box.json" || die "no box.json"
  project_env "$s"
  vm_up "$s" build
}
