# The environment of a dev shell, as a file a shell can source: what nix develop would set up, taken
# by running the shell's own derivation as far as stdenv's setup and writing down what it exported.
shell:
shell.overrideAttrs (old: {
  name = "claude-box-devshell.sh";
  phases = [ "capture" ];
  capture = ''
    {
      # stdenv's bash has no compgen
      for v in $(awk 'BEGIN { for (k in ENVIRON) print k }' | sort); do
        [[ $v =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        case $v in
          # what belongs to this build and not to the shell
          HOME|PWD|OLDPWD|TMP|TMPDIR|TEMP|TEMPDIR|TERM|SHELL|SHLVL|USER|_|out|outputs|name|builder|system|phases|capture) ;;
          NIX_BUILD_TOP|NIX_BUILD_CORES|NIX_LOG_FD|NIX_STORE|NIX_ENFORCE_PURITY|NIX_SSL_CERT_FILE|SSL_CERT_FILE|shellHook) ;;
          __*|passAsFile) ;;
          PATH|XDG_DATA_DIRS) printf 'export %s=%q:$%s\n' "$v" "''${!v}" "$v" ;;
          *) printf 'export %s=%q\n' "$v" "''${!v}" ;;
        esac
      done
      printf '%s\n' "''${shellHook-}"
    } > $out
  '';
})
