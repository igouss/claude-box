# The commands of claude-box. Sourced by claude-box.

cmd_up() {
  local name env dir work flake attr backend inside= rex=
  [[ ${2-} != --inside ]] || inside=true
  [[ ${2-} != --rex ]] || inside=true rex=1
  box_name "${1-}"; box_up "$1" "$root/$name"
  [[ -z $rex ]] || rex_host "$root/$name"
  echo "$name"
}

cmd_run() {
  local e=${1-} name sid mode=--session-id json=() s run rc env dir work flake attr backend inside= report= v pass= rex= text
  box_name "$e"; shift
  if [[ ${1-} == --inside ]]; then inside=true; shift; fi
  if [[ ${1-} == --rex ]]; then inside=true rex=1; shift; fi
  if [[ ${1-} =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]; then sid=$1 mode=--resume; shift; else sid=$(uuidgen); fi
  if [[ ${1-} == --json ]]; then json=(-p --input-format stream-json --output-format stream-json --verbose); shift; fi
  s=$root/$name run=$s/run/$$
  box_up "$e" "$s"
  echo "$sid" > "$run"
  [[ -z $restate_ingress ]] || report=" Whoever started you can follow your progress: now and then run claude-box-report '<one line on where you are>' in Bash."
  trap : INT TERM   # outlive the session so its id is still reported
  if [[ $inside == true ]]; then
    # The whole of Claude Code in the box: nothing of it touches the host but its window. The guest
    # may not know this terminal by name, so it is told a common one.
    for v in ANTHROPIC_API_KEY ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CODE_EXPERIMENTAL_CODE_MODE DEBUG; do
      [[ -z ${!v-} ]] || pass+="$v=$(printf %q "${!v}") "
    done
    text="DISABLE_UPDATES=1 DISABLE_INSTALLATION_CHECKS=1 ${pass}exec $(jq -r '.claude | @sh' "$s/box.json") $(printf '%q ' "$mode" "$sid" "${json[@]}" \
      --append-system-prompt "You are running inside a sandbox (the box $name): your tools act on its files, not on the machine of whoever you work for, apart from the project in $PWD, which is shared with it.$report" "$@")"
    if [[ -n $rex ]]; then
      # Claude Code in a session of the box's own Rex server: it has no window here and does not end
      # with this command. Any Rex client that reaches the host named after the box shows it.
      rm -f "$run"
      ((${#json[@]} == 0)) || die "--rex starts a session to look at; leave out --json"
      rex_host "$s"
      rex -S "$name" new "claude-${sid%%-*}" --cwd "$dir" --shell=none -- /run/current-system/sw/bin/claude-box-enter "$dir" "$text" >/dev/null \
        || die "could not start a Rex session in $name"
      echo "$sid" > "$s/last"
      echo "session $sid runs in the Rex session claude-${sid%%-*} on the Rex host $name (ssh://$name.claude-box, unix://$rt/rex/$name.sock)" >&2
      exit 0
    fi
    v=-T; [[ -t 0 && -t 1 ]] && v=-t
    in_box "$s" "$v" "TERM=xterm-256color COLORTERM=truecolor $text"
    rc=$?
    rm -f "$run"; echo "$sid" > "$s/last"
    if ((${#json[@]})); then jq -nc --arg name "$name" --arg env "$e" --arg sid "$sid" '{type: "claude_box", $name, $env, session_id: $sid}'
    else echo "session $sid in box $name; resume with: ${CLAUDE_BOX_NAME:+CLAUDE_BOX_NAME=$name }claude-box run $e $sid" >&2; fi
    exit $rc
  fi
  CLAUDE_BOX_STATE=$s CLAUDE_BOX_RUN=$run CLAUDE_CODE_TMPDIR=$s/io/tmp CLAUDE_CODE_SHELL_PREFIX=$here/claude-box-exec \
    claude "$mode" "$sid" "${json[@]}" \
    --append-system-prompt "Bash commands run inside a sandbox (the box $name), where $PWD is mounted at $work and $PWD is a symlink to it. Paths that commands print under $work are the same files as under $PWD; the file tools run outside the sandbox and need the $PWD form.$report" "$@"
  rc=$?
  sid=$(<"$run"); rm -f "$run"; echo "$sid" > "$s/last"
  if ((${#json[@]})); then jq -nc --arg name "$name" --arg env "$e" --arg sid "$sid" '{type: "claude_box", $name, $env, session_id: $sid}'
  else echo "session $sid in box $name; resume with: ${CLAUDE_BOX_NAME:+CLAUDE_BOX_NAME=$name }claude-box run $e $sid" >&2; fi
  exit $rc
}

cmd_envs() {
  local f
  for f in "$PWD" "$user_flake" "path:$builtin_flake"; do
    [[ $f == path:* ]] || grep -qs claudeBoxes "$f/flake.nix" || continue
    nix eval --json "$f#claudeBoxes.$system" --apply builtins.attrNames 2>/dev/null | jq -r --arg f "${f#path:}" '.[] | "\(.)\t\($f)"'
  done | awk -F'\t' '!seen[$1]++ { printf "%-16s %s\n", $1, $2 }'
}

cmd_list() {
  local s env dir work flake attr backend inside
  printf '%-24s %-12s %-10s %-8s %s\n' BOX ENV STATUS SESSIONS DIR
  for s in "$root"/*/; do
    s=${s%/}; [[ -e $s/box.json ]] || continue
    facts "$s"
    printf '%-24s %-12s %-10s %-8s %s\n' "${s##*/}" "$env" "$(status "$s")" "$(runs "${s##*/}" | wc -l)" "$dir"
  done
}

cmd_sessions() {
  local f s env dir work flake attr backend inside
  printf '%-24s %-8s %-36s %-12s %s\n' BOX PID SESSION UPTIME DIR
  for f in $(runs); do
    s=${f%/run/*}; facts "$s"
    printf '%-24s %-8s %-36s %-12s %s\n' "${s##*/}" "${f##*/}" "$(<"$f")" "$(ps -o etime= -p "${f##*/}" | tr -d ' ')" "$dir"
  done
}

cmd_inspect() {
  local s f; box "${1-}"
  jq -r --arg status "$(status "$s")" --arg state "$s" --arg runs "$(readlink -f "$s/runner")" --arg last "$(cat "$s/last" 2>/dev/null || echo none)" '
    "box:      \(.name)", "env:      \(.env)", "from:     \(if (.flake // "") == "" then .attr else "\(.flake)#\(.attr)" end)",
    "runs:     \($runs)", "status:   \($status)", "unit:     claude-box-\(.name)",
    "dir:      \(.dir)", "work:     \(.work)", "claude:   \(if .inside then "in the box" else "on the host" end)", "restate:  \(.restate.ingress // "no")", "shares:   \([.shares[].tag] | join(" "))",
    "state:    \($state)", "last:     \($last)"' "$s/box.json"
  echo "sessions:"; for f in $(runs "${s##*/}"); do echo "          $(<"$f") pid ${f##*/} up $(ps -o etime= -p "${f##*/}" | tr -d ' ')"; done
}

cmd_shell() {
  local s env dir work flake attr backend inside; box "${1-}"; shift
  facts "$s"
  [[ $PWD/ == "$dir"/* ]] || cd "$dir" || exit
  vm_up "$s"
  if (($#)); then in_box "$s" -T "exec $(printf '%q ' "$@")"; else in_box "$s" -t "exec bash -i"; fi
  exit
}

# The launcher's only child is claude; ending it lets the launcher report the session id and exit.
end_runs() { local f; for f in "$@"; do pkill -TERM -P "${f##*/}"; done; }

cmd_stop() {
  local a f found
  (($#)) || usage
  for a; do
    found=; a=$(here "$a")
    if [[ -e $root/$a/box.json ]]; then
      found=1; end_runs $(runs "$a"); systemctl --user stop "claude-box-$a" 2>/dev/null; systemctl --user stop "claude-box@$a" 2>/dev/null
    else
      for f in $(runs); do [[ ${f##*/} == "$a" || $(<"$f") == "$a" ]] && { found=1; end_runs "$f"; }; done
    fi
    [[ -n $found ]] || die "no box or running session '$a'"
  done
}

cmd_rm() {
  local force= a s
  [[ ${1-} == -f ]] && { force=1; shift; }
  (($#)) || usage
  for a; do
    box "$a"; a=${s##*/}
    if [[ -n $(runs "$a") ]]; then
      [[ -n $force ]] || die "$a has running sessions; stop them or use rm -f"
      end_runs $(runs "$a")
    fi
    systemctl --user stop "claude-box-$a" 2>/dev/null; systemctl --user stop "claude-box@$a" 2>/dev/null
    rm -f "$rt/$a.ssh" "$rt/$a.ctl"
    rex hosts remove "$a" >/dev/null 2>&1
    # A session may have left read-only directories behind, as a Nix store of its own has.
    chmod -R u+w "$s" 2>/dev/null
    rm -rf "$s" || die "$a was not wholly removed; see $s"
  done
}
