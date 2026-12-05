#!/bin/sh
# Table-driven checks. Each file under test/cases lists inputs and the
# expected result, one per line: expect<TAB>input. # starts a comment.
set -eu

cd "$(dirname "$0")/.."
root=$(pwd)

fail=0
ng() { printf 'NG  %s\n' "$1"; fail=1; }
ok() { printf 'ok  %s\n' "$1"; }

tab=$(printf '\t')
work=$(mktemp -d "${TMPDIR:-/tmp}/cases.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Print "expect<TAB>input" lines without comments or blanks.
cases() { grep -vE '^(#|$)' "$1"; }

# Hook scripts are run through a scratch HOME that links them and the global
# settings as init/links does.
mkdir -p "$work/home/.claude/hooks"
grep -E '^claude/(hooks/|settings\.json )' init/links | while read -r src dst; do
  ln -s "$root/$src" "$work/home/$dst"
done

# Hooks: run every Bash PreToolUse hook of the global settings and keep the
# strictest decision, in the order deny, ask, allow. They run in a scratch
# repository on the branch topic. The branches merged, feature/merged, and
# later have a merged pull request whose head is the first commit, and later
# has moved on since.
# The gh stub fails for ghfail and finds no pull request for other branches.
# The scripts under test/fixtures/scripts sit at the top of the repository,
# untracked, for the commands that run a script file.
# A \n in the command stands for a newline.
hooks="$work/hooks"
jq -r '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command' \
  claude/settings.json >"$hooks"
topic="$work/topic"
git init -q -b topic "$topic"
cp test/fixtures/scripts/* "$topic"
commit() { git -C "$topic" -c user.name=t -c user.email=t@example.com commit -q --allow-empty --no-verify -m "$1"; }
commit first
first=$(git -C "$topic" rev-parse HEAD)
git -C "$topic" branch merged
git -C "$topic" branch feature/merged
git -C "$topic" branch ghfail
git -C "$topic" branch unmerged
commit second
git -C "$topic" branch later
cat >"$work/gh" <<EOF
#!/bin/sh
# gh pr list --head <branch> --state merged --json headRefOid --jq ...
case "\$4" in
  merged | feature/merged | later) echo $first ;;
  ghfail) exit 1 ;;
esac
EOF
chmod +x "$work/gh"
while IFS="$tab" read -r expect cmd; do
  got=pass
  while IFS= read -r h; do
    d=$(jq -n --arg c "$cmd" '{tool_input: {command: ($c | gsub("\\\\n"; "\n"))}}' |
      (cd "$topic" && HOME="$work/home" GUARD_BRANCH_GH="$work/gh" sh -c "$h") |
      jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null || true)
    case "$d:$got" in
      deny:*) got=deny ;;
      ask:pass | ask:allow) got=ask ;;
      allow:pass) got=allow ;;
    esac
  done <"$hooks"
  if [ "$got" = "$expect" ]; then ok "hook $expect: $cmd"; else ng "hook $expect, got $got: $cmd"; fi
done <<EOF
$(cases test/cases/hooks.tsv)
EOF

# Permission log: run every PermissionRequest hook of the global settings with
# HOME in a scratch directory, then read back the last logged command. The
# suggested rule carries the same command and must be masked the same way.
# The log is split by month, so read the newest file. The hooks must print
# nothing, or Claude Code may take the output as a decision.
plog="$work/plog"
jq -r '.hooks.PermissionRequest[]?.hooks[].command' claude/settings.json >"$plog"
while IFS="$tab" read -r expect cmd; do
  out=
  while IFS= read -r h; do
    out=$out$(jq -n --arg c "$cmd" \
      '{session_id: "s", cwd: "/x", agent_type: "Explore", tool_name: "Bash", tool_input: {command: $c},
        permission_suggestions: [{type: "addRules", rules: [{toolName: "Bash", ruleContent: $c}]}]}' |
      HOME="$work/home" sh -c "$h")
  done <"$plog"
  log=
  for f in "$work"/home/.claude/permission-requests-*.jsonl; do [ -f "$f" ] && log=$f; done
  got=$( [ -n "$log" ] && tail -n 1 "$log" |
    jq -r 'if .agent_type == "Explore" and .permission_suggestions[0].rules[0].ruleContent == .tool_input.command
      then .tool_input.command else "suggestion or agent_type differs" end' || true)
  if [ "$got" != "$expect" ]; then
    ng "permission-log $expect, got $got: $cmd"
  elif [ -n "$out" ]; then
    ng "permission-log printed $out: $cmd"
  else
    ok "permission-log $expect: $cmd"
  fi
done <<EOF
$(cases test/cases/permission-log.tsv)
EOF

# WebFetch provenance: hand every file under test/fixtures/webfetch to the
# hooks of the global settings for its event and tool, with HOME in the
# scratch directory, twice: a later prompt must not drop earlier records.
# Then ask the PreToolUse hooks for WebFetch about each URL of the table, in
# session $wf_s, and keep the strictest decision.
# The recording hooks must exit 0 and print nothing: UserPromptSubmit output
# becomes context for Claude, and its exit 2 blocks the prompt. They must
# write nowhere but the ledger directory.
# The deciding hooks must exit 0 and name their event, and a deny must tell
# Claude to use WebSearch, which is what Claude reads.
wf_s=0f8fad5b-d9cb-469f-a165-70867728950e
wf_dir="$work/home/.claude/webfetch-provenance"
# event_hooks <event> <tool>: the commands of the event whose matcher is the
# tool, or that have no matcher when the tool is empty.
event_hooks() {
  jq -r --arg e "$1" --arg t "$2" '.hooks[$e][]?
    | select(if $t == "" then (.matcher // "") == "" else .matcher == $t end)
    | .hooks[].command' claude/settings.json
}
# wf_decide <session> <url> [agent id]: allow, ask, deny, or pass when no hook
# decides. Anything wrong with a hook's output wins over every decision. A \n
# or \t in the url stands for a newline or a tab.
wf_decide() {
  got=pass
  bad=
  while IFS= read -r h; do
    [ -n "$h" ] || continue
    out=$(jq -n --arg s "$1" --arg u "$2" --arg a "${3:-}" '{hook_event_name: "PreToolUse",
        session_id: $s, cwd: "/x", tool_name: "WebFetch", tool_use_id: "toolu_9",
        tool_input: {url: ($u | gsub("\\\\n"; "\n") | gsub("\\\\t"; "\t")), prompt: "p"}}
        + (if $a == "" then {} else {agent_id: $a, agent_type: "general-purpose"} end)' |
      HOME="$work/home" sh -c "$h" 2>/dev/null
      echo "exit=$?")
    code=${out##*exit=}
    d=$(printf '%s' "${out%exit=*}" | jq -r '.hookSpecificOutput // {}
      | if .hookEventName != "PreToolUse" then "bad-event"
        elif .permissionDecision == "deny" and ((.permissionDecisionReason // "") | contains("WebSearch") | not)
          then "deny-without-reason"
        else .permissionDecision // "none" end' 2>/dev/null) || d='bad-json'
    [ "$code" = 0 ] || d="exit-$code"
    case "$d:$got" in
      :*) ;;
      allow:pass) got=allow ;;
      ask:pass | ask:allow) got=ask ;;
      deny:*) got=deny ;;
      allow:* | ask:*) ;;
      *) bad=$d ;;
    esac
  done <<EOF
$(event_hooks PreToolUse WebFetch)
EOF
  printf '%s' "${bad:-$got}"
}
wf_check() {
  if [ "$2" = "$1" ]; then ok "webfetch-provenance $1: $3"; else ng "webfetch-provenance $1, got $2: $3"; fi
}
find "$work/home" | sort >"$work/before"
for f in test/fixtures/webfetch/*.json test/fixtures/webfetch/*.json; do
  e=$(jq -r '.hook_event_name' "$f")
  t=$(jq -r '.tool_name // ""' "$f")
  n=0
  while IFS= read -r h; do
    [ -n "$h" ] || continue
    n=$((n + 1))
    out=$(HOME="$work/home" sh -c "$h" <"$f" 2>&1; echo "exit=$?")
    if [ "$out" != exit=0 ]; then ng "webfetch-provenance $e hook printed or failed: $out: $f"; fi
  done <<EOF
$(event_hooks "$e" "$t")
EOF
  if [ "$n" -gt 0 ]; then ok "webfetch-provenance $e hook ran: $f"; else ng "webfetch-provenance no $e hook for $t: $f"; fi
done
stray=$(find "$work/home" | sort | comm -13 "$work/before" - | grep -v "^$wf_dir\(/\|$\)" || true)
if [ -z "$stray" ]; then ok "webfetch-provenance writes only under its directory"; else ng "webfetch-provenance wrote outside its directory: $stray"; fi
while IFS="$tab" read -r expect url; do
  wf_check "$expect" "$(wf_decide "$wf_s" "$url")" "$url"
done <<EOF
$(cases test/cases/webfetch-provenance.tsv)
EOF
# Subagents fetch with an agent id, and the same session's records hold there
wf_check allow "$(wf_decide "$wf_s" 'https://found.example/a/b?x=1' a1)" 'subagent: https://found.example/a/b?x=1'
wf_check deny "$(wf_decide "$wf_s" 'https://attacker.example/?d=secret' a1)" 'subagent: https://attacker.example/?d=secret'
# A session id that is not a plain name reaches no ledger, even one that
# resolves to the ledger of $wf_s, and a missing one denies too
for s in "./$wf_s" ".//$wf_s" "../webfetch-provenance/$wf_s" "$wf_s/" '' '*' '.' '..'; do
  wf_check deny "$(wf_decide "$s" 'https://found.example/a/b?x=1')" "found.example in session '$s'"
done
# An empty URL and a long one that was never recorded
wf_check deny "$(wf_decide "$wf_s" '')" 'empty url'
long="https://attacker.example/?d=$(head -c 9000 /dev/zero | tr '\0' a)"
wf_check deny "$(wf_decide "$wf_s" "$long")" 'url of 9000 bytes'
# A hook that fails or times out must block the fetch, not let it through
# A hook narrowed by if may not run at all
n=$(jq -r '[.hooks.PreToolUse[]? | select(.matcher == "WebFetch") | .hooks[]]
  | "\(length) \([.[] | select(.onFailure != "block" or has("if"))] | length)"' claude/settings.json)
case "$n" in
  0\ *) ng "no PreToolUse hook for WebFetch" ;;
  *\ 0) ok "WebFetch hooks block on failure and have no if" ;;
  *) ng "WebFetch hooks without onFailure block, or with if: ${n#* }" ;;
esac
# The gh hooks are the only guard against gh writes, since the sandbox
# auto-allows commands that no rule names. They must block on failure and run
# for every Bash call, since gh may stand after ; or &&
n=$(jq -r '[.hooks.PreToolUse[]? | select(.matcher == "Bash") | .hooks[]
  | select(.command | contains("guard-gh-write.sh") or contains("gh[[:space:]]+api"))]
  | "\(length) \([.[] | select(.onFailure != "block" or has("if"))] | length)"' claude/settings.json)
case "$n" in
  "2 0") ok "gh hooks block on failure and have no if" ;;
  *) ng "gh hooks: want 2 that block on failure without if, got (count, bad) $n" ;;
esac
# The hooks decide every fetch. A WebFetch allow rule would also open its
# domain to sandboxed Bash, and a bare one lets a fetch through when no hook
# decides
r=$(jq -r '[.permissions.allow[]? | select(startswith("WebFetch"))] | join(" ")' claude/settings.json)
if [ -z "$r" ]; then ok "no WebFetch allow rule"; else ng "WebFetch allow rules: $r"; fi

# Deny, ask, and allow: match each command against the Bash() rules of
# permissions.deny, permissions.ask, or permissions.allow as shell globs.
# As in the docs, a trailing " *" that is the rule's only wildcard also
# matches the bare command: Bash(ls *) matches ls.
# https://code.claude.com/docs/en/permissions
# Each rule must be the only rule of its kind that matches some case
# expecting its kind. So a rule added without a case fails, and so does one
# that another rule already covers.
# Claude Code checks deny, then ask, then allow, so a case that expects allow
# must match no deny or ask rule.
matches() {
  # shellcheck disable=SC2254 # the rule is the glob
  case "$1" in $2) return 0 ;; esac
  case "$2" in
    *'*'*' *') ;;
    *' *') if [ "$1" = "${2% \*}" ]; then return 0; fi ;;
  esac
  return 1
}
for kind in deny ask allow; do
  jq -r --arg k "$kind" '.permissions[$k][]? | select(startswith("Bash(")) | .[5:-1]' \
    claude/settings.json >"$work/$kind"
done
for kind in deny ask allow; do
  rules="$work/$kind"
  sole="$work/$kind.sole"
  : >"$sole"
  while IFS="$tab" read -r expect cmd; do
    n=0
    while IFS= read -r r; do
      if matches "$cmd" "$r"; then n=$((n + 1)); last=$r; fi
    done <"$rules"
    if [ "$n" -gt 0 ]; then got=$kind; else got=pass; fi
    if [ "$got" = "$expect" ]; then ok "$kind $expect: $cmd"; else ng "$kind $expect, got $got: $cmd"; fi
    if [ "$n" = 1 ] && [ "$expect" = "$kind" ]; then printf '%s\n' "$last" >>"$sole"; fi
    if [ "$kind:$expect" = allow:allow ]; then
      for k in deny ask; do
        while IFS= read -r r; do
          if matches "$cmd" "$r"; then ng "allow case taken first by $k rule $r: $cmd"; fi
        done <"$work/$k"
      done
    fi
  done <<EOF
$(cases "test/cases/$kind.tsv")
EOF
  missing=0
  while IFS= read -r r; do
    if ! grep -qxF -- "$r" "$sole"; then ng "$kind rule is the only match of no $kind case: $r"; missing=1; fi
  done <"$rules"
  if [ "$missing" = 0 ]; then ok "every $kind rule is the only match of some $kind case"; fi
done

# WebFetch: a domain deny also denies the host to the sandbox. Check each rule
# of the table, then every deny rule of the settings. The sandbox honors a
# bare * and a leading *. that excludes the apex; any other * has no effect.
# shellcheck disable=SC2016 # $a, $r, $d are jq variables
cuts='[.sandbox.network.allowedDomains[]? | ascii_downcase] as $a
  | $r | capture("^WebFetch\\(domain:(?<d>[^)]+)\\)").d | ascii_downcase
  | . as $d
  | select($a | any(
      if $d == "*" then true
      elif ($d | startswith("*.")) then endswith($d[1:])
      else . == $d
      end))'
while IFS="$tab" read -r expect rule; do
  if [ -n "$(jq -r --arg r "$rule" "$cuts" claude/settings.json)" ]; then got='cut'; else got='keep'; fi
  if [ "$got" = "$expect" ]; then ok "webfetch $expect: $rule"; else ng "webfetch $expect, got $got: $rule"; fi
done <<EOF
$(cases test/cases/webfetch.tsv)
EOF
for f in claude/settings.json .claude/settings.json; do
  hit=$(jq -r '.permissions.deny[]?' "$f" | while IFS= read -r rule; do
    jq -r --arg r "$rule" "$cuts" "$f"
  done)
  if [ -z "$hit" ]; then ok "$f denies no sandbox domain to WebFetch"; else ng "$f denies a sandbox domain to WebFetch: $hit"; fi
done

# Ignore: ask git whether each path is ignored by this repository's
# .gitignore_global, in a scratch repository.
ign="$work/ignore"
git init -q "$ign"
while IFS="$tab" read -r expect path; do
  if git -C "$ign" -c core.excludesFile="$root/.gitignore_global" check-ignore -q --no-index "$path"; then
    got=ignored
  else
    got=tracked
  fi
  if [ "$got" = "$expect" ]; then ok "ignore $expect: $path"; else ng "ignore $expect, got $got: $path"; fi
done <<EOF
$(cases test/cases/ignore.tsv)
EOF

# Secrets: stage each line in a scratch repository and scan the index, as the
# commit hook does. The patterns come from this repository's .gitconfig, not
# from whatever is linked into $HOME.
repo="$work/repo"
export GIT_CONFIG_GLOBAL="$root/.gitconfig" GIT_CONFIG_NOSYSTEM=1
git init -q "$repo"
while IFS="$tab" read -r expect line; do
  printf '%s\n' "$line" >"$repo/f.txt"
  git -C "$repo" add f.txt
  if (cd "$repo" && git secrets --scan --cached >/dev/null 2>&1); then got=pass; else got=detect; fi
  if [ "$got" = "$expect" ]; then ok "secrets $expect: $line"; else ng "secrets $expect, got $got: $line"; fi
done <<EOF
$(cases test/cases/secrets.tsv)
EOF

# colima: put a hostinfo that prints the input ahead of PATH, then read the
# --cpus and --memory values from make -n colima-start.
mkdir -p "$work/bin"
while IFS="$tab" read -r expect out; do
  printf '#!/bin/sh\nprintf "%%b\\n" '\''%s'\''\n' "$out" >"$work/bin/hostinfo"
  chmod +x "$work/bin/hostinfo"
  if run=$(PATH="$work/bin:$PATH" make -s -n colima-start 2>/dev/null); then
    got=$(printf '%s\n' "$run" | tr -s ' \\\n' '   ' |
      sed -n 's/.*--cpus \([0-9]*\).*--memory \([0-9]*\).*/\1 \2/p')
  else
    got=error
  fi
  if [ "$got" = "$expect" ]; then ok "colima $expect: $out"; else ng "colima $expect, got $got: $out"; fi
done <<EOF
$(cases test/cases/colima.tsv)
EOF

exit $fail
