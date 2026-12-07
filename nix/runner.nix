# mkBox: the NixOS system of an environment, and the two programs that run it as a box.
#   claude-box-vm <facts.json>   in the box's state directory: the shares' daemons, then the VM, in the foreground
#   claude-box-vm-stop           there too: presses the guest's power button and waits
#   claude-box-ns <facts.json> <directory> <shell text>
#                                the same environment without a VM: one command in a bubblewrap namespace
{ nixpkgs, microvm, system }:
{ modules ? [ ], devShell ? null }:
let
  inherit (nixpkgs) lib;
  nixos = lib.nixosSystem {
    inherit system;
    modules = [
      microvm.nixosModules.microvm
      ./box.nix
      # nixpkgs#... inside the box is the nixpkgs it was built from, which the host's store already holds.
      { nix.registry.nixpkgs.flake = nixpkgs; }
    ] ++ lib.optional (devShell != null) { box.devShell = devShell; } ++ modules;
  };
  inherit (nixos) pkgs;
  cfg = nixos.config.microvm;
  vm = pkgs.writeShellScriptBin "claude-box-vm" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.jq pkgs.coreutils cfg.virtiofsd.package ]}:$PATH
    facts=''${1:?usage: claude-box-vm <facts.json>, in the state directory of the box}
    ssh=$(jq -r .ssh "$facts")

    # The guest's user is 1000; the daemons run as whoever starts the box and translate between the two.
    translate=()
    if [ "$(id -u)" != 1000 ] || [ "$(id -g)" != 1000 ]; then
      translate=(--translate-uid "map:1000:$(id -u):1" --translate-gid "map:1000:$(id -g):1")
    fi

    # One virtiofsd per share, without a sandbox of its own: it never needs to act as anyone else.
    sockets=()
    share() { # socket source read-only cache [more arguments]
      local ro=()
      [ "$3" != true ] || ro=(--readonly)
      rm -f "$1"
      virtiofsd --socket-path="$1" --shared-dir="$2" --sandbox none --cache "$4" "''${ro[@]}" "''${@:5}" &
      sockets+=("$1")
    }
    ${lib.concatMapStrings (s: ''
      share ${lib.escapeShellArgs [ s.socket s.source (lib.boolToString s.readOnly) s.cache ]} ${lib.optionalString (s.tag != "ro-store") ''"''${translate[@]}"''}
    '') cfg.shares}
    # The shares that differ per box: the project, the home, Claude Code's scratch, the host's caches.
    devices=()
    while IFS=$'\t' read -r tag source ro cache; do
      share "fs-$tag.sock" "$source" "$ro" "$cache" "''${translate[@]}"
      devices+=(-chardev "socket,id=fs-$tag,path=fs-$tag.sock" -device "vhost-user-fs-pci,chardev=fs-$tag,tag=$tag")
    done < <(jq -r '.shares[] | [.tag, .source, (.readOnly // false), (.cache // "auto")] | @tsv' "$facts")
    for s in "''${sockets[@]}"; do
      for ((i = 0; i < 200; i++)); do [ -S "$s" ] && continue 2; sleep 0.05; done
      echo "claude-box-vm: no virtiofsd came up at $s" >&2; exit 1
    done

    ${lib.optionalString (nixos.config.box.store == "overlay") ''
      # What the host's store holds now, for the guest's nix database.
      "$(jq -r .nixStore "$facts")" --dump-db > "$(jq -r .io "$facts")/host-store.reg"
    ''}
    rm -f "$ssh"
    exec ${cfg.declaredRunner}/bin/microvm-run "''${devices[@]}" \
      -netdev "user,id=usernet,hostfwd=unix:$ssh-:22" \
      -device "virtio-net-pci,netdev=usernet,mac=02:00:00:00:00:01,romfile=" \
      -fw_cfg "name=opt/io.systemd.credentials/claude-box.facts,file=$facts"
  '';

  # The guest's /etc with the few files NixOS would write at boot, and places for what the host binds in.
  nsEtc = pkgs.runCommand "claude-box-ns-etc" { } ''
    cp -a ${nixos.config.system.build.etc}/etc $out
    chmod -R u+w $out
    cd $out
    rm -f passwd group resolv.conf hosts
    echo 'root:x:0:0::/root:/bin/sh' > passwd
    echo 'box:x:1000:1000::/home/box:${pkgs.bash}/bin/bash' >> passwd
    printf 'root:x:0:\nbox:x:1000:\n' > group
    touch resolv.conf hosts
    mkdir -p kache
    touch kache/config.toml
  '';
  # No VM: a namespace over the host's kernel, with the environment's packages, variables, files and
  # dev shell, the same shares under the same paths, the host's network and the host's nix daemon.
  # It starts in milliseconds and runs no services, so it suits a check or a judge, not a database.
  ns = pkgs.writeShellScriptBin "claude-box-ns" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.jq pkgs.coreutils pkgs.bubblewrap ]}:$PATH
    facts=''${1:?usage: claude-box-ns <facts.json> <directory> <shell text>}
    run=$(dirname "$facts")/ns
    mkdir -p "$run"
    {
      echo 'export NIX_REMOTE=daemon'
      if [ "$(jq -r '.restate != null' "$facts")" = true ]; then
        echo "export CLAUDE_BOX_RESTATE_INGRESS=$(jq -r '.restate.hostIngress | @sh' "$facts")"
        if [ "$(jq -r '.restate.ca != null' "$facts")" = true ]; then
          jq -r .restate.ca "$facts" > "$run/restate-ca.pem"
          echo "export CLAUDE_BOX_RESTATE_CA=$run/restate-ca.pem"
        fi
      fi
      if [ "$(jq -r '.kache != null' "$facts")" = true ]; then
        echo 'export RUSTC_WRAPPER=/kache/bin/kache'
        echo 'export PATH=/kache/bin:$PATH'
        echo 'export CARGO_TERM_HYPERLINKS=''${CARGO_TERM_HYPERLINKS:-true}'
      fi
    } > "$run/env.sh"
    {
      if [ "$(jq -r '.kache != null' "$facts")" = true ]; then
        printf '[cache]\nreadonly_store = "/kache-host"\n'
        ${lib.optionalString nixos.config.box.kachePublish ''
          printf 'remote_key_listing = false\n[cache.remote]\ntype = "filesystem"\npath = "%s"\nprefix = "artifacts"\n' "$(jq -r .kache.remote "$facts")"
        ''}
      fi
    } > "$run/kache.toml"

    args=(--unshare-user --uid 1000 --gid 1000 --unshare-pid --unshare-ipc --unshare-uts --die-with-parent
      --hostname "$(jq -r .name "$facts")" --proc /proc --dev /dev --tmpfs /tmp --dir /run/claude-box
      --ro-bind /nix/store /nix/store --bind /nix/var/nix/daemon-socket /nix/var/nix/daemon-socket
      --ro-bind ${nsEtc} /etc --ro-bind /etc/resolv.conf /etc/resolv.conf --ro-bind /etc/hosts /etc/hosts
      --ro-bind "$run/kache.toml" /etc/kache/config.toml --ro-bind "$run/env.sh" /run/claude-box/env.sh
      --symlink ${nixos.config.system.build.toplevel} /run/current-system
      --symlink ${pkgs.bash}/bin/bash /bin/bash --symlink ${pkgs.bash}/bin/sh /bin/sh --symlink ${pkgs.coreutils}/bin/env /usr/bin/env
      --symlink ${nixos.config.programs.nix-ld.package}/libexec/nix-ld /lib64/ld-linux-x86-64.so.2
      --symlink "$(jq -r .io "$facts")/env.sh" /run/claude-box/project-env.sh)
    while IFS=$'\t' read -r source target ro; do
      ${lib.optionalString (!nixos.config.box.kachePublish) ''case $source in */kache/remote) continue ;; esac''}
      if [ "$ro" = true ]; then args+=(--ro-bind "$source" "$target"); else args+=(--bind "$source" "$target"); fi
    done < <(jq -r '.shares[] | [.source, .target, (.readOnly // false)] | @tsv' "$facts")
    ${lib.concatMapStrings (m: ''
      args+=(${if m.readOnly then "--ro-bind" else "--bind"} ${lib.escapeShellArgs [ m.source m.target ]})
    '') nixos.config.box.mounts}
    while read -r d; do args+=(--dir "$d"); done < <(jq -r '.dirs[]' "$facts")
    while IFS=$'\t' read -r path target; do args+=(--symlink "$target" "$path"); done < <(jq -r '.links[] | [.path, .target] | @tsv' "$facts")
    ${lib.concatStrings (lib.mapAttrsToList (path: f: ''
      args+=(--symlink ${f.source} ${lib.escapeShellArg "/home/box/${path}"})
    '') nixos.config.box.files)}
    # Nothing of the host's environment: a NixOS host's would even tell the profile it had been read.
    exec bwrap "''${args[@]}" --clearenv --setenv HOME /home/box --setenv USER box --setenv TERM "''${TERM:-dumb}" --chdir / \
      ${nixos.config.system.path}/bin/claude-box-enter "$2" "$3"
  '';
  stop = pkgs.writeShellScriptBin "claude-box-vm-stop" "exec ${cfg.declaredRunner}/bin/microvm-shutdown";
in
pkgs.symlinkJoin {
  name = "claude-box-vm";
  paths = [ vm stop ns ];
  passthru = { inherit nixos; };
}
