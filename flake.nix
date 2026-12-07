{
  description = "claude-box: Claude Code on the host, its Bash tool in a NixOS microVM built from a Nix environment";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/5d2b81a7a3be3e2f832879028e4d60abbf58e9a0";
  inputs.microvm = { url = "github:microvm-nix/microvm.nix"; inputs.nixpkgs.follows = "nixpkgs"; };
  inputs.home-manager = { url = "github:nix-community/home-manager"; inputs.nixpkgs.follows = "nixpkgs"; };

  outputs = { self, nixpkgs, microvm, home-manager }:
    let
      inherit (nixpkgs) lib;
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      mkBox = import ./nix/runner.nix { inherit nixpkgs microvm system; };
      # envs/<name>.nix, or envs/<name>/default.nix with the files it refers to beside it
      envs = lib.mapAttrs' (f: _: lib.nameValuePair (lib.removeSuffix ".nix" f) (./envs + "/${f}"))
        (lib.filterAttrs (f: kind: kind == "directory" || lib.hasSuffix ".nix" f) (builtins.readDir ./envs));
    in
    {
      # mkBox { modules; devShell ? null; }: a box, for the claudeBoxes of your own flake.
      lib.mkBox = mkBox;
      # What claude-box run <name> starts: one box per environment, whatever directory it then serves.
      claudeBoxes.${system} = lib.mapAttrs (_: env: mkBox { modules = [ env ]; }) envs;

      nixosModules = lib.mapAttrs (_: env: import env) envs;
      homeManagerModules.default = import ./nix/home-manager.nix self;
      templates.default = { path = ./template; description = "A project that declares its own claude-box"; };

      packages.${system} = rec {
        claude-box = pkgs.callPackage ./nix/package.nix { flake = self; };
        service = pkgs.callPackage ./nix/service.nix { inherit claude-box; };
        default = claude-box;
      };

      checks.${system} = import ./nix/checks.nix { inherit self pkgs mkBox home-manager; };
    };
}
