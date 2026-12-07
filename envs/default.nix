# The baseline environment. An environment is a NixOS module for the box's guest, so anything NixOS can
# configure is available; box.nix adds two options of its own. Copy this file to envs/<name>.nix, or to
# envs/<name>/default.nix to keep files beside it, and start it with: claude-box run <name>
{ pkgs, ... }: {
  environment.systemPackages = with pkgs; [ git curl jq ripgrep fd gnumake gcc which less ];

  # environment.variables.EXAMPLE = "seen by every command";
  # box.files.".config/tool/config.toml".text = "x = 1";     # or .source = ./config.toml
  # box.mounts = [ { source = "/home/me/data"; target = "/data"; readOnly = true; } ];
  # microvm.vcpu = 8;
  # microvm.mem = 16384;    # MiB
  # services.postgresql.enable = true;
}
