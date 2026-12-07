# programs.claude-box for home-manager: the command, where your environments are, the host's side of
# the kache sharing, and the Restate endpoint as a user service.
self:
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.claude-box;
  inherit (lib) mkOption mkEnableOption types;
  packages = self.packages.${pkgs.stdenv.hostPlatform.system};
  package = cfg.package.override { userFlake = cfg.flake; restateIngress = cfg.restate.ingress; restateCa = cfg.restate.caFile; };
in
{
  options.programs.claude-box = {
    enable = mkEnableOption "claude-box, Claude Code with its Bash tool in a NixOS microVM";
    package = mkOption { type = types.package; default = packages.claude-box; defaultText = "claude-box of this flake"; };
    flake = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/home/me/dotfiles";
      description = ''
        The flake whose claudeBoxes are your environments, as claude-box run <name> finds them.
        Unset: ~/.config/claude-box when it holds a flake, and the environments claude-box brings otherwise.
      '';
    };
    restate = {
      ingress = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "https://restate-ingress.example";
        description = "A Restate ingress that commands inside a box may call, with claude-box-call and claude-box-report.";
      };
      caFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "The CA that signed the ingress's certificate, when it is not a public one. A path on the host, read when a box is made.";
      };
    };
    kache.remote = mkEnableOption ''
      the host's kache reading what boxes compiled. This writes ~/.config/kache/config.toml, which
      then is no longer yours to edit by hand'';
    service = {
      enable = mkEnableOption ''
        the Restate endpoint (ClaudeBox, Workspace, Patterns, Solve) as a user service. It runs
        commands and agents for whoever can reach it or the Restate ingress it is registered with'';
      package = mkOption { type = types.package; default = packages.service.override { claude-box = package; }; defaultText = "service of this flake"; };
      listen = mkOption { type = types.str; default = "9081"; description = ''A port on loopback, or "host:port".''; };
      path = mkOption {
        type = types.listOf types.str;
        default = [ "%h/.nix-profile/bin" "%h/.local/bin" "/run/current-system/sw/bin" "/nix/var/nix/profiles/default/bin" "/usr/local/bin" "/usr/bin" ];
        description = "Where the service finds nix, systemctl and claude.";
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    { home.packages = [ package ]; }

    (lib.mkIf cfg.kache.remote {
      xdg.configFile."kache/config.toml".text = ''
        # Written by home-manager, programs.claude-box.kache.remote.
        [cache]
        # Boxes publish what they compile here; the host only reads it.
        remote_readonly = true
        # Ask the directory for each key when it is needed, not a list read once a minute.
        remote_key_listing = false

        [cache.remote]
        type = "filesystem"
        path = "${config.xdg.stateHome}/claude-box/kache/remote"
        prefix = "artifacts"
      '';
    })

    (lib.mkIf cfg.service.enable {
      systemd.user.services.claude-box-service = {
        Unit.Description = "claude-box on Restate";
        Service = {
          ExecStart = lib.getExe cfg.service.package;
          Environment = [ "CLAUDE_BOX_LISTEN=${cfg.service.listen}" "PATH=${lib.concatStringsSep ":" cfg.service.path}" ];
          Restart = "on-failure";
        };
        Install.WantedBy = [ "default.target" ];
      };
    })
  ]);
}
