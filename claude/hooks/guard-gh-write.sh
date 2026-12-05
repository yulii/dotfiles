#!/bin/sh
# PreToolUse hook for Bash. Ask for every gh that may write to GitHub.
# sandbox.autoAllowBashIfSandboxed runs any command that no rule names without
# a prompt, and the sandbox holds the GitHub credentials, so gh gist create
# would publish unasked.
#
# Reads pass: help, version, search, status, completion, auth status without
# a token flag, and the subcommands view, list, status, diff, checks, watch,
# download, and get. gh api is left to its own hook, which reads the method.
#
# Text after the first heredoc and quoted text are not read, so gh named in a
# message passes. Missed: gh run by a script (guard-script-github.sh reads
# those), by xargs, or through a variable such as $GH.
c=$(jq -r '.tool_input.command // ""')

# Drop everything after the first heredoc, then quotes, which may span lines
rs=$(printf '\036')
bare=$(printf '%s\n' "$c" |
  awk '/<</ { sub(/<<.*/, ""); print; exit } { print }' |
  tr '\n' "$rs" |
  sed -E "s/('[^']*'|\"([^\"\\\\]|\\\\.)*\")//g" |
  tr "$rs" '\n')

hit=$(printf '%s\n' "$bare" | tr ';|&(){}`' '\n' | awk '
  {
    n = split($0, w, /[[:space:]]+/); i = 1
    while (i <= n && (w[i] == "" || w[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ ||
      w[i] ~ /^(command|env|time|nohup|exec|then|do|else|elif|!|\$)$/)) i++
    if (i > n || w[i] !~ /(^|\/)gh$/) next
    s = w[i + 1]; t = w[i + 2]
    if (s == "" || s ~ /^(help|--help|-h|version|--version|search|status|completion|api)$/) next
    if (s == "auth" && t == "status" && $0 !~ /[[:space:]](-t|--show-token)([[:space:]]|$)/) next
    if (s != "auth" && t ~ /^(view|list|status|diff|checks|watch|download|get)$/) next
    sub(/^[[:space:]]+/, ""); print; exit
  }')
[ -n "$hit" ] || exit 0

jq -n --arg l "$hit" '{hookSpecificOutput: {hookEventName: "PreToolUse",
  permissionDecision: "ask",
  permissionDecisionReason: "GitHub に書き込みうる gh: \($l)。読み取り（view・list・status・diff・checks など）以外は確認する。"}}'
exit 0
