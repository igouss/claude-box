{
  description = "claude-box: Claude Code on the host, its Bash tool in a NixOS microVM built from an environment in ./envs";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/5d2b81a7a3be3e2f832879028e4d60abbf58e9a0";
  inputs.microvm = { url = "github:microvm-nix/microvm.nix"; inputs.nixpkgs.follows = "nixpkgs"; };

  outputs = { nixpkgs, microvm, ... }:
    let
      inherit (nixpkgs) lib;
      # envs/<name>.nix, or envs/<name>/default.nix with the files it refers to beside it
      envs = lib.mapAttrs' (f: _: lib.nameValuePair (lib.removeSuffix ".nix" f) (./envs + "/${f}"))
        (lib.filterAttrs (f: kind: kind == "directory" || lib.hasSuffix ".nix" f) (builtins.readDir ./envs));
    in
    {
      inherit envs;

      # host is one box's box.json, written by ./claude-box; box.nix says what is in it.
      # The result's bin/claude-box-vm runs the VM in the foreground, in the directory that gets its sockets,
      # and bin/claude-box-vm-stop, run there too, shuts it down.
      lib.mkBox = host:
        let
          system = lib.nixosSystem {
            system = "x86_64-linux";
            modules = [ microvm.nixosModules.microvm ./box.nix envs.${host.env} { _module.args = { inherit host nixpkgs; }; } ];
          };
          cfg = system.config.microvm;
        in
        system.pkgs.symlinkJoin {
          name = "claude-box-vm";
          paths = [ (system.pkgs.writeShellScriptBin "claude-box-vm" ''
          ${lib.optionalString (system.config.box.store == "overlay") ''
            # What the host's store holds now, for the guest's nix database.
            ${lib.escapeShellArg host.nixStore} --dump-db > ${lib.escapeShellArg host.state}/io/host-store.reg
          ''}
          # One virtiofsd per share, run as the user and without a sandbox of its own: the guest's user
          # has the host user's uid, so the daemon never needs to act as anyone else.
          ${lib.concatMapStrings (s: ''
            rm -f ${lib.escapeShellArg s.socket}
            ${lib.getExe cfg.virtiofsd.package} --socket-path=${lib.escapeShellArg s.socket} \
              --shared-dir=${lib.escapeShellArg s.source} --sandbox none --cache ${s.cache} \
              ${lib.optionalString s.readOnly "--readonly"} &
          '') cfg.shares}
          for s in ${lib.escapeShellArgs (map (s: s.socket) cfg.shares)}; do
            until [ -S "$s" ]; do sleep 0.05; done
          done
          exec ${cfg.declaredRunner}/bin/microvm-run
        '')
            # Presses the guest's power button and waits, so the guest's disks are written out.
            (system.pkgs.writeShellScriptBin "claude-box-vm-stop" "exec ${cfg.declaredRunner}/bin/microvm-shutdown") ];
        };
    };
}
