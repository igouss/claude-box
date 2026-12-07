# Every claude-box microVM: the options an environment may set under box, and the guest around them.
# host holds what ./claude-box knows about one box:
#   name env  user uid gid home key  port  dir work state  nixStore (the host's nix-store command)
#   kache = null or { store; bin; }  rustup = null or its path
{ config, host, nixpkgs, lib, pkgs, modulesPath, ... }:
let
  cfg = config.box;
  inherit (lib) mkOption types;
  home = "/home/box";
  owned = "0755 ${host.user} ${host.user} -";
  # "a/b/c" -> [ "a" "a/b" ]
  parents = path:
    let parts = lib.splitString "/" path;
    in map (n: lib.concatStringsSep "/" (lib.take n parts)) (lib.range 1 (builtins.length parts - 1));
  shares =
    # Claude Code's file tools change the project on the host between commands, so the guest must not
    # trust what it remembers of it.
    [ { source = host.dir; target = host.work; cache = "never"; }
      # Claude Code's scratch directory and the project's own dev environment, under the host's path.
      { source = "${host.state}/io"; target = "${host.state}/io"; }
      { source = "${host.state}/home"; target = home; } ]
    # The host's compiler cache, read-only, with the kache that wrote it and the toolchains it was written for.
    ++ lib.optionals (host.kache != null) [
      { source = host.kache.store; target = "/kache-host"; readOnly = true; }
      { source = host.kache.bin; target = "/kache/bin"; readOnly = true; } ]
    ++ lib.optional (host.rustup != null) { source = host.rustup; target = host.rustup; readOnly = true; }
    ++ cfg.mounts;
in
{
  imports = [ (modulesPath + "/profiles/minimal.nix") ];

  options.box = {
    store = mkOption {
      default = "overlay";
      description = ''
        How nix commands inside the box reach a store. Either way the box reads the host's /nix/store.
        overlay: the box has its own nix daemon and a writable layer over the host's store, kept in the
          box's state as nix-overlay.img; what it builds or fetches stays in the box.
        host: the box talks to the host's nix daemon; what it builds lands in the host's store, for the
          host and every box. The box can then make the host build anything.
      '';
      type = types.enum [ "overlay" "host" ];
    };
    storeSize = mkOption { default = 51200; type = types.ints.positive; description = "Most the overlay may hold, in MiB; the image is sparse."; };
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
    networking.hostName = host.name;
    system.stateVersion = lib.trivial.release;

    microvm = {
      hypervisor = "qemu";
      # The build NixOS's own tests run on: no display or audio stack.
      qemu.package = pkgs.qemu_test;
      vcpu = lib.mkDefault 4;
      mem = lib.mkDefault 8192;
      # User-mode networking needs no privileges on the host; ssh comes in through the forwarded port.
      interfaces = [ { type = "user"; id = "usernet"; mac = "02:00:00:00:00:01"; } ];
      forwardPorts = [ { from = "host"; host.address = "127.0.0.1"; host.port = host.port; guest.port = 22; } ];
      # The host's store is the guest's store, so nothing is copied into an image; a store path never
      # changes, so the guest may cache it for good. virtiofs, since qemu's 9p shows every file as root's.
      shares = [ { proto = "virtiofs"; tag = "ro-store"; source = "/nix/store"; mountPoint = "/nix/.ro-store"; readOnly = true; cache = if cfg.store == "host" then "auto" else "always"; } ]
        ++ lib.imap0 (i: s: {
          proto = "virtiofs"; tag = "share${toString i}"; inherit (s) source; mountPoint = s.target;
          readOnly = s.readOnly or false; cache = s.cache or "auto";
        }) shares;
    };

    systemd.network.networks."10-usernet" = { matchConfig.Type = "ether"; networkConfig.DHCP = "yes"; };
    networking.firewall.enable = false;

    # The host user's uid and gid: files in the shares then belong to the one who works on them, and the
    # virtiofsd of each share, which runs as that user, is never asked to act as anyone else.
    users.mutableUsers = false;
    users.groups.${host.user}.gid = host.gid;
    users.users.${host.user} = {
      isNormalUser = true;
      inherit (host) uid;
      inherit home;
      group = host.user;
      extraGroups = [ "wheel" ];
      openssh.authorizedKeys.keys = [ host.key ];
    };
    security.sudo.wheelNeedsPassword = false;
    services.openssh = { enable = true; settings.PasswordAuthentication = false; };

    environment.variables = lib.mkIf (host.kache != null) { RUSTC_WRAPPER = "/kache/bin/kache"; KACHE_READONLY_STORE = "/kache-host"; };
    environment.extraInit = lib.mkIf (host.kache != null) "export PATH=/kache/bin:$PATH";

    systemd.tmpfiles.rules =
      # A dev environment resolved on the host keeps state under the host's home; here that is scratch space.
      [ "d ${host.home} ${owned}"
        # Claude Code knows the project by its host path, so that path leads to the mount.
        "L+ ${host.dir} - - - - ${host.work}"
        # Scripts that name /bin/bash; nix-ld below is for binaries built for other distributions.
        "L+ /bin/bash - - - - ${pkgs.bash}/bin/bash" ]
      ++ map (d: "d ${home}/${d} ${owned}") (lib.unique (lib.concatMap parents (builtins.attrNames cfg.files)))
      ++ lib.mapAttrsToList (path: f: "L+ ${home}/${path} - - - - ${f.source}") cfg.files;
    programs.nix-ld.enable = true;

    nix.settings = { experimental-features = [ "nix-command" "flakes" ]; trusted-users = [ host.user ]; };
    # nixpkgs#... is the nixpkgs this guest was built from, which the host's store already holds.
    nix.registry.nixpkgs.flake = nixpkgs;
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
      unitConfig.RequiresMountsFor = [ "/nix/.rw-store" "${host.state}/io" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      path = [ config.nix.package pkgs.util-linux ];
      script = ''
        mkdir -p /nix/.rw-store/db /nix/var/nix/db
        mountpoint -q /nix/var/nix/db || mount --bind /nix/.rw-store/db /nix/var/nix/db
        [ ! -s ${host.state}/io/host-store.reg ] || nix-store --load-db < ${host.state}/io/host-store.reg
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
