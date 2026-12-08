# Rex Rune, an unofficial Linux client for the Rex multiplexer, in a bubblewrap sandbox: it sees the
# system read-only, a home of its own, the Wayland socket, the GPU, and the Rex sockets of claude-box
# boxes ($XDG_RUNTIME_DIR/claude-box/rex). No network, no D-Bus, no ssh keys, none of the user's files.
{ lib, writeShellScriptBin, makeDesktopItem, symlinkJoin, bubblewrap, coreutils
, # the client to run; null: the one the user installed at ~/.local/bin/rex-rune, which uses the host's libraries
  rex-rune ? null
}:
let
  script = writeShellScriptBin "rex-rune-sandboxed" ''
    # rex-rune-sandboxed <box>        the Rex server in that box (made with claude-box run <env> --rex)
    # rex-rune-sandboxed [options]    options of rex-rune as they are
    set -euo pipefail
    PATH=${lib.makeBinPath [ coreutils ]}:$PATH
    rt=''${XDG_RUNTIME_DIR:?}
    home=''${XDG_STATE_HOME:-$HOME/.local/state}/rex-rune-sandbox
    program=${if rex-rune == null then "$HOME/.local/bin/rex-rune" else "${rex-rune}/bin/rex-rune"}
    [[ -x $program ]] || { echo "rex-rune-sandboxed: no Rex Rune at $program" >&2; exit 1; }
    mkdir -p "$home" "$rt/claude-box/rex"
    if [[ ''${1-} == [A-Za-z0-9]* ]]; then
      [[ -S $rt/claude-box/rex/$1.sock ]] || { echo "rex-rune-sandboxed: no Rex socket for the box $1; start it with claude-box up <env> --rex" >&2; exit 1; }
      set -- --endpoint "unix://$rt/claude-box/rex/$1.sock" "''${@:2}"
    fi
    args=(--unshare-all --die-with-parent --new-session --clearenv
      --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run --ro-bind /sys /sys --ro-bind /etc /etc --dev-bind /dev/dri /dev/dri
      --dir "$rt" --ro-bind "$rt/''${WAYLAND_DISPLAY:?}" "$rt/$WAYLAND_DISPLAY" --bind "$rt/claude-box/rex" "$rt/claude-box/rex"
      --tmpfs /home --bind "$home" "$HOME"
      --setenv HOME "$HOME" --setenv USER "''${USER:-user}" --setenv PATH /usr/bin:/run/current-system/sw/bin --setenv XDG_RUNTIME_DIR "$rt"
      --setenv WAYLAND_DISPLAY "$WAYLAND_DISPLAY" --setenv XDG_SESSION_TYPE wayland --setenv LANG "''${LANG:-C.UTF-8}"
      --setenv REX_RUNE_NO_UPDATE_CHECK 1 --chdir "$HOME")
    # The system as it is laid out here: /usr with links to it, or a NixOS.
    for d in /usr /opt /nix/store /run/current-system /run/opengl-driver; do
      [[ -e $d ]] && args+=(--ro-bind "$d" "$d")
    done
    for d in /bin /sbin /lib /lib64; do
      [[ -L $d ]] && args+=(--symlink "$(readlink "$d")" "$d")
    done
    for d in /dev/nvidia0 /dev/nvidiactl /dev/nvidia-modeset /dev/nvidia-uvm /dev/nvidia-uvm-tools; do
      [[ -e $d ]] && args+=(--dev-bind "$d" "$d")
    done
    [[ $program == /nix/store/* ]] || args+=(--ro-bind "$program" "$program")
    # A client from the Nix store on a system that is not NixOS does not find the GPU drivers by
    # itself: they are the host's, and so are the libraries they load.
    if [[ $program == /nix/store/* && ! -e /run/opengl-driver && -d /usr/share/vulkan ]]; then
      args+=(--setenv XDG_DATA_DIRS /usr/share --setenv LD_LIBRARY_PATH /usr/lib)
    fi
    exec ${bubblewrap}/bin/bwrap "''${args[@]}" "$program" "$@"
  '';
  desktop = makeDesktopItem {
    name = "rex-rune-sandboxed";
    desktopName = "Rex Rune (sandboxed)";
    comment = "The Rex servers of claude-box boxes";
    exec = "rex-rune-sandboxed";
    icon = "dev.shuv.rex-rune";
    categories = [ "System" "TerminalEmulator" ];
  };
in
symlinkJoin {
  name = "rex-rune-sandboxed";
  paths = [ script desktop ] ++ lib.optional (rex-rune != null) rex-rune;
  # The client's own launcher would start it outside the sandbox.
  postBuild = ''
    rm -f $out/share/applications/dev.shuv.rex-rune.desktop $out/bin/rex-rune $out/bin/rex-*probe
  '';
  meta.mainProgram = "rex-rune-sandboxed";
}
