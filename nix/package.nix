# The claude-box command, with the programs it calls and the flake it was built from. nix, systemd and
# claude are the host's own.
{ lib, stdenvNoCC, bash, coreutils, findutils, gnugrep, gnused, jq, openssh, procps, socat, util-linux
, flake
, # the flake whose claudeBoxes are the user's environments; null: ~/.config/claude-box when it is a flake
  userFlake ? null
, # a Restate ingress boxes may call back to, and the file of the CA that signed its certificate
  restateIngress ? null
, restateCa ? null
, # the Rex multiplexer for --rex; null: the rex on the host's PATH, copied into boxes
  rex ? null
}:
stdenvNoCC.mkDerivation {
  pname = "claude-box";
  version = "0.2.0";
  src = ../claude-box;
  dontUnpack = true;
  buildInputs = [ bash ];
  installPhase = ''
    install -Dm755 $src $out/bin/claude-box
    install -Dm644 -t $out/libexec/claude-box ${../lib}/*.sh
    substituteInPlace $out/bin/claude-box \
      --replace-fail "@deps@" "${lib.makeBinPath ([ coreutils findutils gnugrep gnused jq openssh procps socat util-linux ] ++ lib.optional (rex != null) rex)}" \
      --replace-fail "@lib@" "$out/libexec/claude-box" \
      --replace-fail "@flake@" "${flake}" \
      --replace-fail "@userFlake@" "${lib.optionalString (userFlake != null) userFlake}" \
      --replace-fail "@restateIngress@" "${lib.optionalString (restateIngress != null) restateIngress}" \
      --replace-fail "@restateCa@" "${lib.optionalString (restateCa != null) (toString restateCa)}"
    patchShebangs $out/bin
    ln -s claude-box $out/bin/claude-box-exec
  '';
  meta.mainProgram = "claude-box";
}
