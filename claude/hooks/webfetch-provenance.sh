#!/bin/sh
# Hook for UserPromptSubmit, PostToolUse on WebSearch, and PreToolUse on
# WebFetch. WebFetch runs outside the sandbox and a GET is enough to send
# what Claude read to any host in the URL. So a fetch goes only to a URL whose
# source Claude did not write, and never asks: a prompt nobody reads stops
# nothing.
#
# A ledger per session under ~/.claude/webfetch-provenance records
# - URLs the user typed (UserPromptSubmit; not in a subagent, whose prompt
#   Claude wrote)
# - URLs in the WebSearch result list (tool_response.results[].content[].url;
#   not the echoed query, the summary text, or an error)
# PreToolUse allows a URL in the ledger of its session, or any URL on an
# official documentation host, and denies the rest with a reason for Claude.
#
# URLs are compared after normalization: http becomes https, the scheme and
# host are lowercased, a leading www. and the fragment are dropped, and so are
# trailing slashes of a path without a query. A URL with whitespace, a
# backslash, non-ASCII text, user info, a port, or a host that is not a plain
# dotted name is never recorded nor allowed.
#
# Missed: a URL chosen among many that an attacker got listed by a search
# engine, a few bits per fetch; text written by Claude that reaches
# UserPromptSubmit without an agent_id, if any does.
set -u
umask 077
dir="$HOME/.claude/webfetch-provenance"
input=$(cat)

# shellcheck disable=SC2016 # $h, $r, and $s are jq variables
lib='
def docs: ["code.claude.com", "docs.github.com", "github.blog", "rfc-editor.org",
  "opentofu.org", "developer.hashicorp.com", "registry.terraform.io",
  "golangci-lint.run", "staticcheck.dev", "staticcheck.io", "go.dev",
  "docs.sqlc.dev", "docs.docker.com", "biomejs.dev", "cli.github.com",
  "docs.cloud.google.com", "firebase.google.com"];
def norm:
  strings
  | select(test("[^\\x21-\\x7e]|\\\\") | not)
  | capture("^(?<s>[A-Za-z]+)://(?<h>[^/?#@:\\[\\]%]+)(?<r>([/?#].*)?)$")
  | select(.s | ascii_downcase | . == "http" or . == "https")
  | (.h | ascii_downcase | sub("^www\\."; "")) as $h
  | select($h | test("^[a-z0-9-]+(\\.[a-z0-9-]+)+$"))
  | (.r | sub("#.*$"; "") | if contains("?") then . else sub("/+$"; "") end) as $r
  | {url: "https://\($h)\($r)", host: $h};
def sid: .session_id | strings | select(test("^[A-Za-z0-9][A-Za-z0-9_-]*$"));
'

sid=$(printf '%s' "$input" | jq -r "$lib sid" 2>/dev/null)
event=$(printf '%s' "$input" | jq -r '.hook_event_name // empty')

# record: append the normalized URLs on stdin that the ledger of the session
# lacks. Recording never fails the event and prints nothing: UserPromptSubmit
# output becomes context for Claude.
record() {
  [ -n "$sid" ] || return 0
  mkdir -p "$dir" && touch "$dir/$sid" || return 0
  new=$(grep -vFx -f "$dir/$sid") || return 0
  printf '%s\n' "$new" >>"$dir/$sid"
}

case "$event" in
  UserPromptSubmit)
    printf '%s' "$input" | jq -r "$lib"'select((.agent_id // "") == "")
      | [.prompt | strings | scan("https?://[A-Za-z0-9._~:/?#@!$&*+,;=%-]+"; "i")
         | sub("[.,;:!?]+$"; "") | norm | .url] | unique[]' 2>/dev/null | record 2>/dev/null
    exit 0
    ;;
  PostToolUse)
    printf '%s' "$input" | jq -r "$lib"'select(.tool_name == "WebSearch")
      | [.tool_response | objects | .results[]? | objects | .content[]? | objects
         | .url | norm | .url] | unique[]' 2>/dev/null | record 2>/dev/null
    exit 0
    ;;
  PreToolUse) ;;
  *) exit 0 ;;
esac

ledger=/dev/null
if [ -n "$sid" ] && [ -f "$dir/$sid" ]; then ledger="$dir/$sid"; fi
printf '%s' "$input" | jq -c --rawfile ledger "$ledger" "$lib"'
  select(.tool_name == "WebFetch")
  | ([.tool_input.url | norm][0]) as $n
  | ($n != null and (any(docs[]; . == $n.host) or any($ledger | split("\n")[]; . == $n.url))) as $ok
  | {hookSpecificOutput: {hookEventName: "PreToolUse",
      permissionDecision: (if $ok then "allow" else "deny" end),
      permissionDecisionReason: (if $ok
        then "利用者の発言か WebSearch の結果にある URL、または公式ドキュメント"
        else "WebFetch が取得できるのは、利用者が書いた URL、WebSearch の結果一覧にある URL、公式ドキュメントのホストだけ。この URL はどれでもない。WebSearch で探し、結果に出た URL をそのまま渡す。"
        end)}}'
