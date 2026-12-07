{
  description = "A project that declares its own claude-box";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.claude-box = { url = "github:igouss/claude-box"; inputs.nixpkgs.follows = "nixpkgs"; };

  outputs = { self, nixpkgs, claude-box }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
    in
    {
      devShells.${system}.default = pkgs.mkShell { packages = [ pkgs.gnumake ]; };

      # claude-box run default, in this directory
      claudeBoxes.${system}.default = claude-box.lib.mkBox {
        # every command in the box starts in the project's dev shell
        devShell = self.devShells.${system}.default;
        modules = [
          claude-box.nixosModules.default
          {
            # environment.systemPackages = [ pkgs.postgresql ];
            # box.files.".config/tool/config.toml".text = "x = 1";
            # box.store = "overlay";
            # microvm.mem = 16384;
          }
        ];
      };
    };
}
