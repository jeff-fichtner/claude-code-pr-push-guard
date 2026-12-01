#!/bin/bash -p
# Claude Code Bash-tool hook: asks before a push that would buy a bot review of an open PR.
# See README.md.
#
# The per-repo answer lives in the main checkout's CLAUDE.local.md as a line
#   Auto-review on push: yes|no
# (markdown emphasis around the value, e.g. **no**, is read too).
#
# PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS (optional): space-separated GitHub owners whose repos
# never auto-review. A repo under one of them with nothing recorded counts as "no"; if that
# is ever wrong, post mode finds out on the first push to a PR and records "yes". Unset, no
# owner is presumed, and every unrecorded repo asks.
#
# pre  (PreToolUse, default) — before a `git push`, a `gh pr ready`, or a `gh pr update-branch`
#   (also through `gh api`). Each one in the command is judged by the repo it is aimed at:
#   no          -> allow silently
#   yes         -> ask the user, with the cost spelled out
#   missing     -> ask the user, and tell the agent to detect and record it first
#   cannot tell -> ask the user, and say what could not be read
#
# post (PostToolUse) — after a `git push` in a repo that counts as "no": a detached
#   background check waits ~30s, then asks GitHub whether Copilot was requested on the
#   pushed branch's PR within 2 minutes of the push. If so, it records "yes" (and says why),
#   so the next push asks. Never flips "yes" back to "no".
#
# This file starts the guard. The guard is pr-push-guard.pl beside it: a perl program that
# reads the command the way a shell does (quotes, heredocs, comments, groups, substitutions,
# functions, scripts handed to another shell), so text inside a quoted message is never taken
# for a command, and a `cd` counts only where it takes effect.
#
# Wired up in settings.json:
#   hooks.PreToolUse  matcher "Bash" -> pr-push-guard.sh
#   hooks.PostToolUse matcher "Bash" -> pr-push-guard.sh post
# Needs bash (3.2 is enough), git 2.31 or later and perl 5.14 or later; post mode also needs
# gh, signed in.
#
# -p on the first line: bash then takes no options, start-up file or functions from the
# environment, so nothing set there can stop this script part-way.

# A guard that cannot do its work must not let a push through. Wherever it cannot, it exits 2:
# that blocks the tool call and shows the message, so the cause is found at once.
type -P perl >/dev/null 2>&1 || { echo "pr-push-guard: perl is required and was not found on PATH" >&2; exit 2; }
# The program is beside this file. Started through a link, that is beside the file the link
# leads to.
self=${BASH_SOURCE[0]}
hops=0
while [ -L "$self" ] && [ "$hops" -lt 16 ]; do
  target=$(readlink "$self") || break
  case $target in /*) self=$target ;; *) self=$(dirname "$self")/$target ;; esac
  hops=$((hops + 1))
done
program=${self%.sh}.pl
[ -r "$program" ] || { echo "pr-push-guard: its program, $program, is missing" >&2; exit 2; }
# The program runs on the modules that ship with perl and on nothing the environment adds.
unset PERL5LIB PERLLIB PERL5OPT PERL5DB PERL_UNICODE

mode=${1:-pre}
# `read` fails at the end of its input and succeeds at a NUL byte: input that holds one would
# be read only up to it.
if IFS= read -r -d '' input; then echo "pr-push-guard: the hook input holds a NUL byte" >&2; exit 2; fi
[ -n "$input" ] || { echo "pr-push-guard: no hook input on standard input" >&2; exit 2; }

# No command this guard acts on is written without one of these words. A quote or a backslash
# can stand inside a word (pu''sh), and JSON spells any letter as a \u escape, so input
# holding either is always handed to the program.
case $input in
  *'\'* | *"'"* | *push* | *ready* | *update-branch* | *PullRequest* | *Branch* | *updateRef* | *merges* | *refs* | *contents* | *graphql*) ;;
  *) exit 0 ;;
esac

# --- pre: ask before a push that costs a review ------------------------------------
# The program says how it ended: 10, it has nothing to say; 11, its answer is written; 2, it
# has said why it could not do its work. Any other end, a silent 0 among them, is a program
# that did not run to its end (a file cut short, say), and blocks the call. `command` keeps a
# shell function named perl from standing in for it.
if [ "$mode" != post ]; then
  printf '%s' "$input" | command perl "$program" pre
  status=$?
  case $status in
    10 | 11) exit 0 ;;
    2) exit 2 ;;
  esac
  echo "pr-push-guard: its program ended with status $status and no answer" >&2
  exit 2
fi

# --- post: detect auto-review coming back on --------------------------------------
# Post mode only records; where its program has nothing to report, or fails, it stops here.
target=$(printf '%s' "$input" | command perl "$program" post)
[ $? -eq 11 ] && [ -n "$target" ] || exit 0
{ IFS= read -r dir; IFS= read -r local_md; IFS= read -r common; IFS= read -r branches; } <<<"$target"

# 5s of slack for clock skew between this machine and GitHub.
since=${PR_PUSH_GUARD_SINCE:-$(date -u -v-5S +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-5 seconds' +%Y-%m-%dT%H:%M:%SZ)}

# The branches the push names; when it names none, the current branch.
[ -n "$branches" ] || branches=$(git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null | grep -vx HEAD)

check() {
  sleep "${PR_PUSH_GUARD_DELAY:-30}"
  cd "$dir" || return
  for b in $branches; do
    pr=$(gh pr list --head "$b" --state all --limit 1 --json number -q '.[0].number' 2>/dev/null)
    [ -n "$pr" ] || continue
    # The program prints the time of the first Copilot review request within two minutes
    # after the push, read from the pages of the PR's timeline.
    hit=$(gh api --paginate "repos/{owner}/{repo}/issues/$pr/timeline" 2>/dev/null | command perl "$program" requested "$since")
    if [ -n "$hit" ]; then
      if [ -e "$local_md" ]; then
        sed -i.bak -E 's/^(.*[Aa][Uu][Tt][Oo]-[Rr][Ee][Vv][Ii][Ee][Ww] [Oo][Nn] [Pp][Uu][Ss][Hh]:[[:space:]]*[*_]*)[Nn][Oo]([^A-Za-z]|$)/\1yes\2/' "$local_md" && rm -f "$local_md.bak"
      else
        mkdir -p "$common/info"
        grep -qxF CLAUDE.local.md "$common/info/exclude" 2>/dev/null || echo CLAUDE.local.md >> "$common/info/exclude"
      fi
      grep -qiE 'auto-review on push:[[:space:]]*[*_]*yes([^A-Za-z]|$)' "$local_md" 2>/dev/null || echo "Auto-review on push: yes" >> "$local_md"
      echo "(auto-detected $(date -u +%Y-%m-%dT%H:%M:%SZ): Copilot review requested on #$pr ($b) at $hit, after a push at $since)" >> "$local_md"
      return
    fi
  done
}

if [ -n "$PR_PUSH_GUARD_FOREGROUND" ]; then check; else check </dev/null >/dev/null 2>&1 & disown; fi
exit 0
