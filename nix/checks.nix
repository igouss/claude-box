# nix flake check. box boots a box in the build sandbox, with nothing but the runner. host is a NixOS
# machine with the home-manager module, where claude-box itself makes a box for a user who is not 1000.
{ self, pkgs, mkBox, home-manager }:
let
  inherit (pkgs) lib;
  box = mkBox {
    devShell = pkgs.mkShell { packages = [ pkgs.hello ]; FROM_SHELL = "yes"; };
    modules = [ {
      environment.systemPackages = [ pkgs.jq ];
      environment.variables.FROM_ENV = "yes";
      box.files."notes/readme.txt".text = "a note";
      microvm.vcpu = 2;
      microvm.mem = 1024;
    } ];
  };
in
{
  inherit (self.packages.${pkgs.stdenv.hostPlatform.system}) claude-box;

  box = pkgs.runCommand "claude-box-check-box"
    { requiredSystemFeatures = [ "kvm" ]; nativeBuildInputs = [ box pkgs.openssh pkgs.socat pkgs.jq ]; } ''
    export HOME=$TMPDIR
    s=$TMPDIR/box p=$TMPDIR/proj
    mkdir -p $s/io $s/home $p; cd $s
    ssh-keygen -q -t ed25519 -N "" -f key
    echo from-host > $p/a
    echo 'export FROM_PROJECT=yes' > $s/io/env.sh
    jq -n --arg key "$(cat key.pub)" --arg p $p --arg s $s '{
      name: "checked", $key, ssh: ($s + "/ssh.sock"), io: ($s + "/io"), dir: $p, work: "/work/proj", kache: null,
      shares: [ { tag: "project", source: $p, target: "/work/proj", cache: "never" },
                { tag: "io", source: ($s + "/io"), target: ($s + "/io") },
                { tag: "home", source: ($s + "/home"), target: "/home/box" } ],
      dirs: [ "/home/someone" ], links: [ { path: $p, target: "/work/proj" } ] }' > box.json
    claude-box-vm box.json > console.log 2>&1 &
    box() {
      ssh -F none -i key -o ProxyCommand="socat - UNIX-CONNECT:$s/ssh.sock" -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR box@box "$@"
    }
    enter() { box /run/current-system/sw/bin/claude-box-enter "$1" "$(printf %q "$2")"; }
    for i in $(seq 180); do box true 2>/dev/null && break; sleep 1; done
    box true || { tail -n 80 console.log; exit 1; }
    set -x
    [ "$(box hostname)" = checked ]
    [ "$(box id -u)" = 1000 ]
    [ "$(box cat /work/proj/a)" = from-host ]
    box 'echo from-box > /work/proj/b'
    [ "$(cat $p/b)" = from-box ]
    [ "$(enter $p 'pwd -P')" = /work/proj ]
    [ "$(enter / 'echo env=$FROM_ENV shell=$FROM_SHELL project=$FROM_PROJECT')" = "env=yes shell=yes project=yes" ]
    enter / hello
    [ "$(box cat notes/readme.txt)" = "a note" ]
    box test -w /home/someone
    claude-box-vm-stop
    wait
    touch $out
  '';

  host = pkgs.testers.runNixOSTest {
    name = "claude-box-host";
    nodes.machine = { pkgs, ... }: {
      imports = [ home-manager.nixosModules.home-manager ];
      virtualisation = {
        cores = 4;
        memorySize = 4096;
        # The box is a VM inside this one.
        qemu.options = [ "-cpu host" ];
        additionalPaths = [ box ];
      };
      nix.settings.experimental-features = [ "nix-command" "flakes" ];
      users.users.alice = { isNormalUser = true; uid = 1234; linger = true; };
      home-manager.useGlobalPkgs = true;
      home-manager.users.alice = {
        imports = [ self.homeManagerModules.default ];
        home.stateVersion = "26.11";
        programs.claude-box = { enable = true; kache.remote = true; service.enable = true; };
      };
    };
    testScript = ''
      def alice(cmd):
          return machine.succeed(f"su - alice -c 'export XDG_RUNTIME_DIR=/run/user/1234; cd ~/proj && {cmd}'").strip()

      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("user@1234.service")
      machine.succeed("su - alice -c 'mkdir ~/proj && echo from-host > ~/proj/a'")
      machine.succeed("su - alice -c 'grep -q claude-box/kache/remote ~/.config/kache/config.toml'")
      machine.wait_until_succeeds("su - alice -c 'XDG_RUNTIME_DIR=/run/user/1234 systemctl --user is-active claude-box-service'")

      name = alice("claude-box up ${box}")
      assert name == "box-proj", name
      assert "running" in alice("claude-box list")
      assert alice(f"claude-box shell {name} hostname") == name
      assert alice(f"claude-box shell {name} pwd -P") == "/work/proj"
      assert alice(f"claude-box shell {name} cat a") == "from-host"
      # alice is 1234 here and 1000 in the box; a file made on either side is hers on both
      alice(f"claude-box shell {name} touch b")
      assert alice("stat -c %u b") == "1234"
      assert alice(f"claude-box shell {name} stat -c %u a b") == "1000\n1000"
      # the box's nix is this machine's daemon
      alice(f"claude-box shell {name} nix store info")
      # the same environment as a namespace, without a VM
      alice("CLAUDE_BOX_NAME=light CLAUDE_BOX_BACKEND=namespace claude-box up ${box}")
      light = alice("claude-box shell light sh -c \"hostname; id -u; pwd -P; cat a; echo \\$FROM_ENV \\$FROM_SHELL; hello\"")
      assert light == "light\n1000\n/work/proj\nfrom-host\nyes yes\nHello, world!", light
      alice("claude-box shell light touch c")
      assert alice("stat -c %u c") == "1234"
      alice("claude-box rm light")
      alice(f"claude-box stop {name}")
      assert "stopped" in alice("claude-box list") or "inactive" in alice("claude-box list")
      alice(f"claude-box rm {name}")
    '';
  };
}
