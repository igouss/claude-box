# The Restate endpoint, with claude-box and git beside it. nix, systemd and claude are the host's own.
{ lib, buildNpmPackage, makeWrapper, nodejs, git, claude-box }:
buildNpmPackage {
  pname = "claude-box-service";
  version = "0.2.0";
  src = lib.fileset.toSource {
    root = ../service;
    fileset = lib.fileset.unions [ ../service/package.json ../service/package-lock.json ../service/tsconfig.json ../service/src ];
  };
  npmDepsHash = "sha256-pcEoPSPt0s9PmB0plJoD6TQOBTrrNPFX/6lRL5YN3ME=";
  nativeBuildInputs = [ makeWrapper ];
  postInstall = ''
    makeWrapper ${lib.getExe nodejs} $out/bin/claude-box-service \
      --add-flags $out/lib/node_modules/claude-box-service/dist/index.js \
      --prefix PATH : ${lib.makeBinPath [ claude-box git ]}
  '';
  meta.mainProgram = "claude-box-service";
}
