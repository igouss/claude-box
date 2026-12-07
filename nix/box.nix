# Every claude-box microVM: the options an environment may set under box, and the guest around them.
# Nothing here knows which project, user or host a box serves, so one environment builds once and
# serves every directory. What differs per box arrives at boot as the systemd credential
# claude-box.facts, a JSON file the claude-box command writes and the runner hands to qemu:
#   name  key (ssh public key)  dir work (the project on the host and in the box)  io (Claude Code's scratch)
#   shares = [ { tag; source; target; readOnly; cache; } ]   dirs = [ path ]   links = [ { path; target; } ]
#   kache = null or { remote; }   restate = null or { ingress; ca (PEM text or null); }
{ config, lib, pkgs, modulesPath, ... }:
let
  cfg = config.box;
  inherit (lib) mkOption types;
  user = "box";
  home = "/home/box";
  # "a/b/c" -> [ "a" "a/b" ]
  parents = path:
    let parts = lib.splitString "/" path;
    in map (n: lib.concatStringsSep "/" (lib.take n parts)) (lib.range 1 (builtins.length parts - 1));

  facts = pkgs.writeShellApplication {
    name = "claude-box-facts";
    runtimeInputs = with pkgs; [ jq util-linux coreutils inetutils ];
    text = ''
      f=$CREDENTIALS_DIRECTORY/claude-box.facts
      mkdir -p /run/claude-box
      hostname "$(jq -r .name "$f")"
      jq -r .key "$f" > /run/claude-box/authorized_keys

      # The shares the host chose for this box, each under the path the host named.
      jq -r '.shares[] | [.tag, .target, (if .readOnly then "ro" else "rw" end)] | @tsv' "$f" |
        while IFS=$'\t' read -r tag target mode; do
          ${lib.optionalString (!cfg.kachePublish) ''[ "$tag" != kache-remote ] || continue''}
          mkdir -p "$target"
          mountpoint -q "$target" || mount -t virtiofs -o "$mode" "$tag" "$target"
        done
      jq -r '.dirs[]' "$f" | while read -r d; do install -d -o ${user} -g ${user} "$d"; done
      jq -r '.links[] | [.path, .target] | @tsv' "$f" |
        while IFS=$'\t' read -r path target; do mkdir -p "$(dirname "$path")"; ln -sfn "$target" "$path"; done

      # The home is one of those shares, so what the environment puts in it is linked now.
      ${lib.concatMapStrings (d: "install -d -o ${user} -g ${user} ${lib.escapeShellArg "${home}/${d}"}\n")
        (lib.unique (lib.concatMap parents (builtins.attrNames cfg.files)))}
      ${lib.concatStrings (lib.mapAttrsToList (path: f: "ln -sfn ${f.source} ${lib.escapeShellArg "${home}/${path}"}\n") cfg.files)}

      : > /run/claude-box/env.sh
      io=$(jq -r .io "$f")
      ln -sfn "$io/env.sh" /run/claude-box/project-env.sh
      ln -sfn "$io" /run/claude-box/io

      # Where callbacks go: claude-box-call reads these.
      if [ "$(jq -r '.restate != null' "$f")" = true ]; then
        echo "export CLAUDE_BOX_RESTATE_INGRESS=$(jq -r '.restate.ingress | @sh' "$f")" >> /run/claude-box/env.sh
        if [ "$(jq -r '.restate.ca != null' "$f")" = true ]; then
          jq -r .restate.ca "$f" > /run/claude-box/restate-ca.pem
          echo 'export CLAUDE_BOX_RESTATE_CA=/run/claude-box/restate-ca.pem' >> /run/claude-box/env.sh
        fi
      fi

      # kache from the host: its binaries at /kache/bin, its cache read-only at /kache-host, and a
      # directory every box publishes to. The machine-wide file, so a project's .kache.toml still applies.
      if [ "$(jq -r '.kache != null' "$f")" = true ]; then
        mkdir -p /etc/kache
        {
          echo '[cache]'
          echo 'readonly_store = "/kache-host"'
          ${lib.optionalString cfg.kachePublish ''
            # Ask the directory for each key when it is needed. With listing on, kache works from a
            # list it reads once a minute, and misses what another box published since.
            echo 'remote_key_listing = false'
            echo '[cache.remote]'
            echo 'type = "filesystem"'
            echo "path = \"$(jq -r .kache.remote "$f")\""
            echo 'prefix = "artifacts"'
          ''}
        } > /etc/kache/config.toml
        # On a nightly toolchain cargo tells rustc whether the terminal shows links, and kache keys
        # on it. A terminal on the host says yes, a command arriving over ssh says no, and then
        # neither side could use what the other compiled.
        cat >> /run/claude-box/env.sh <<'EOF'
      export RUSTC_WRAPPER=/kache/bin/kache
      export PATH=/kache/bin:$PATH
      export CARGO_TERM_HYPERLINKS=''${CARGO_TERM_HYPERLINKS:-true}
      EOF
      fi
    '';
  };

  # What the host runs a command through: the environment's settings, then the dev shell it was built
  # with, then what the host knew at boot, then the project's own dev environment resolved on the host.
  enter = pkgs.writeShellScriptBin "claude-box-enter" ''
    # claude-box-enter <directory> <shell text>
    . /etc/profile
    for f in /etc/claude-box/devshell.sh /run/claude-box/env.sh /run/claude-box/project-env.sh; do
      [ ! -s "$f" ] || . "$f"
    done
    cd "$1" || exit
    eval "$2"
  '';

  # A call from inside the box to the Restate ingress the host named. Restate runs a handler once per
  # idempotency key and answers a repeat with the first result, so a command an agent runs twice, or
  # one the harness retries, has its effect once.
  call = pkgs.writeShellScriptBin "claude-box-call" ''
    export PATH=${lib.makeBinPath [ pkgs.curl pkgs.coreutils pkgs.inetutils ]}:$PATH
    usage() {
      echo 'claude-box-call [-k <idempotency key>] [--send] <path> [<json> | -]
        POST <json> (default {}; - reads it from stdin) to <path> of the Restate ingress, such as
        BoxLog/my-box/append, Solve/run-1/question or restate/awakeables/<id>/resolve.
        --send does not wait for the handler. Without -k the key is the box, the path and the body,
        so the same call made twice counts once; give a key of your own when a repeat should count.' >&2
      exit 2
    }
    key= send=
    while :; do
      case ''${1-} in
        -k) key=''${2-}; shift 2 || usage ;;
        --send) send=/send; shift ;;
        *) break ;;
      esac
    done
    [ -n "''${1-}" ] || usage
    [ -n "''${CLAUDE_BOX_RESTATE_INGRESS-}" ] || { echo "claude-box-call: this box was given no Restate ingress" >&2; exit 1; }
    path=''${1#/} body=''${2-}
    [ -n "$body" ] || body='{}'
    [ "$body" != - ] || body=$(cat)
    [ -n "$key" ] || key=$(hostname):$(printf '%s\n%s' "$path" "$body" | sha256sum | cut -c1-32)
    exec curl -sS --fail-with-body --max-time 600 ''${CLAUDE_BOX_RESTATE_CA:+--cacert "$CLAUDE_BOX_RESTATE_CA"} \
      -X POST "''${CLAUDE_BOX_RESTATE_INGRESS%/}/$path$send" \
      -H 'content-type: application/json' -H "idempotency-key: $key" --data-binary "$body"
  '';
  # claude-box-report <message>: a line in this box's log on Restate, which BoxLog/<box>/list shows.
  report = pkgs.writeShellScriptBin "claude-box-report" ''
    export PATH=${lib.makeBinPath [ pkgs.jq pkgs.inetutils ]}:$PATH
    [ $# -gt 0 ] || { echo 'claude-box-report <message>' >&2; exit 2; }
    exec ${call}/bin/claude-box-call --send "BoxLog/$(hostname)/append" "$(jq -nc --arg m "$*" '{ message: $m }')" > /dev/null
  '';
in
{
  imports = [ (modulesPath + "/profiles/minimal.nix") ];

  options.box = {
    store = mkOption {
      default = "host";
      description = ''
        How nix commands inside the box reach a store. Either way the box reads the host's /nix/store.
        host: the box talks to the host's nix daemon; what it builds lands in the host's store, for the
          host and every box. The box can then make the host build anything.
        overlay: the box has its own nix daemon and a writable layer over the host's store, kept in the
          box's state as nix-overlay.img; what it builds or fetches stays in the box.
      '';
      type = types.enum [ "overlay" "host" ];
    };
    kachePublish = mkOption {
      default = true;
      type = types.bool;
      description = ''
        With kache on the host, a box always reads the host's cache. When this is set it also publishes
        what it compiles to a directory every box shares, which the host reads once its own kache names
        that directory as a read-only remote; see the README.
      '';
    };
    storeSize = mkOption { default = 51200; type = types.ints.positive; description = "Most the overlay may hold, in MiB; the image is sparse."; };
    devShell = mkOption {
      default = null;
      type = types.nullOr types.package;
      description = "A dev shell (pkgs.mkShell or alike) whose environment every command in the box starts in.";
      example = lib.literalExpression "self.devShells.x86_64-linux.default";
    };
    files = mkOption {
      default = { };
      description = "Files in the box user's home, by path relative to it; each is a link into the store.";
      example = lib.literalExpression ''{ ".config/tool/config.toml".text = "x = 1"; "notes".source = ./notes; }'';
      type = types.attrsOf (types.submodule ({ name, config, ... }: {
        options.text = mkOption { type = types.nullOr types.lines; default = null; };
        options.source = mkOption { type = types.path; };
        config.source = lib.mkIf (config.text != null) (pkgs.writeText (baseNameOf name) config.text);
      }));
    };
    mounts = mkOption {
      default = [ ];
      description = "Host directories shared into the box. Give source as a string: a path literal would be copied into the store.";
      example = [ { source = "/home/me/data"; target = "/data"; readOnly = true; } ];
      type = types.listOf (types.submodule ({ config, ... }: {
        options.source = mkOption { type = types.str; };
        options.target = mkOption { type = types.str; default = config.source; };
        options.readOnly = mkOption { type = types.bool; default = false; };
      }));
    };
  };

  config = lib.mkMerge [ {
    # qemu's microvm machine does not get past the kernel's first lines with exactly this much memory.
    assertions = [ { assertion = config.microvm.mem != 2048; message = "microvm.mem = 2048 does not boot under qemu; use another amount, such as 2047 or 3072."; } ];
    # The box's own name is set at boot, from the facts.
    networking.hostName = lib.mkDefault "box";
    system.stateVersion = lib.trivial.release;

    microvm = {
      hypervisor = "qemu";
      # The build NixOS's own tests run on: no display or audio stack.
      qemu.package = pkgs.qemu_test;
      vcpu = lib.mkDefault 4;
      mem = lib.mkDefault 8192;
      socket = "control.sock";
      # The host's store is the guest's store, so nothing is copied into an image; a store path never
      # changes, so the guest may cache it for good. virtiofs, since qemu's 9p shows every file as root's.
      # The runner adds the shares the facts name, and the network device ssh comes in through.
      shares = [ { proto = "virtiofs"; tag = "ro-store"; socket = "fs-ro-store.sock"; source = "/nix/store"; mountPoint = "/nix/.ro-store"; readOnly = true; cache = if cfg.store == "host" then "auto" else "always"; } ]
        ++ lib.imap0 (i: m: {
          proto = "virtiofs"; tag = "mount${toString i}"; socket = "fs-mount${toString i}.sock";
          inherit (m) source readOnly; mountPoint = m.target;
        }) cfg.mounts;
    };

    systemd.network.networks."10-usernet" = { matchConfig.Type = "ether"; networkConfig.DHCP = "yes"; };
    networking.firewall.enable = false;

    # One fixed user. The virtiofsd of each share runs as the host's user and translates between the
    # two ids, so files in the shares belong to whoever works on them, on both sides.
    users.mutableUsers = false;
    # The key that may log in arrives at boot, with the facts.
    users.allowNoPasswordLogin = true;
    users.groups.${user}.gid = 1000;
    users.users.${user} = { isNormalUser = true; uid = 1000; inherit home; group = user; extraGroups = [ "wheel" ]; };
    security.sudo.wheelNeedsPassword = false;
    services.openssh = {
      enable = true;
      settings.PasswordAuthentication = false;
      authorizedKeysFiles = lib.mkForce [ "/run/claude-box/authorized_keys" ];
    };

    systemd.services.claude-box-facts = {
      description = "what the host says this box is for";
      wantedBy = [ "multi-user.target" ];
      before = [ "sshd.service" "sshd.socket" "systemd-user-sessions.service" ];
      after = [ "local-fs.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ImportCredential = "claude-box.facts";
        ExecStart = lib.getExe facts;
      };
    };

    environment.systemPackages = [ enter call report ];
    environment.etc."claude-box/devshell.sh" = lib.mkIf (cfg.devShell != null) { source = import ./devshell.nix cfg.devShell; };

    # Scripts that name /bin/bash; nix-ld below is for binaries built for other distributions.
    systemd.tmpfiles.rules = [ "L+ /bin/bash - - - - ${pkgs.bash}/bin/bash" ];
    programs.nix-ld.enable = true;

    nix.settings = { experimental-features = [ "nix-command" "flakes" ]; trusted-users = [ user ]; };
    nix.channel.enable = false;
  }

  (lib.mkIf (cfg.store == "overlay") {
    microvm.writableStoreOverlay = "/nix/.rw-store";
    microvm.volumes = [ { image = "nix-overlay.img"; mountPoint = "/nix/.rw-store"; size = cfg.storeSize; } ];
    # The database lives with the layer it describes, and learns at each boot which paths the host
    # has (the VM's runner dumps them), so the box fetches and builds only what the host lacks.
    systemd.services.claude-box-store = {
      description = "nix database of the store overlay";
      # Not the socket: a nix command that comes early waits there until the database is ready.
      requiredBy = [ "nix-daemon.service" ];
      before = [ "nix-daemon.service" ];
      requires = [ "claude-box-facts.service" ];
      after = [ "claude-box-facts.service" ];
      unitConfig.RequiresMountsFor = [ "/nix/.rw-store" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      path = [ config.nix.package pkgs.util-linux ];
      script = ''
        mkdir -p /nix/.rw-store/db /nix/var/nix/db
        mountpoint -q /nix/var/nix/db || mount --bind /nix/.rw-store/db /nix/var/nix/db
        [ ! -s /run/claude-box/io/host-store.reg ] || nix-store --load-db < /run/claude-box/io/host-store.reg
      '';
    };
  })

  (lib.mkIf (cfg.store == "host") {
    # A second, closed network whose one address is the host's nix daemon: qemu runs socat for each
    # connection, as the host user. The guest offers it where nix looks for a daemon.
    microvm.qemu.extraArgs = [
      "-netdev" "user,id=nixd,restrict=on,net=10.0.3.0/24,guestfwd=tcp:10.0.3.100:8765-cmd:${pkgs.socat}/bin/socat - UNIX-CONNECT:/nix/var/nix/daemon-socket/socket"
      "-device" "virtio-net-device,netdev=nixd,mac=02:00:00:00:00:02"
    ];
    systemd.network.networks."05-nixd" = { matchConfig.MACAddress = "02:00:00:00:00:02"; address = [ "10.0.3.15/24" ]; };
    systemd.sockets.nix-host = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "/nix/var/nix/daemon-socket/socket" ];
      socketConfig.Accept = true;
    };
    systemd.services."nix-host@".serviceConfig = {
      ExecStart = "${pkgs.socat}/bin/socat - TCP:10.0.3.100:8765";
      StandardInput = "socket";
      StandardError = "journal";
    };
    environment.variables.NIX_REMOTE = "daemon";
  }) ];
}
