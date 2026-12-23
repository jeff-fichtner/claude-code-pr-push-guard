#!/bin/bash
# Tests for pr-push-guard.sh: builds throwaway repos with different origins and
# CLAUDE.local.md records, pipes Bash-tool commands into the hook, and checks whether it
# asks. Post mode runs in the foreground against a fake `gh`, so nothing touches GitHub.
#
# usage: bash pr-push-guard.test.sh   (from any directory; exit 1 on any failure)
# Many tests hand the status of a condition straight to `ok`.
# shellcheck disable=SC2319

hook="$(cd "$(dirname "$0")" && pwd)/pr-push-guard.sh"
export PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS='Example-Owner another-owner'
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# On Windows, `ln -s` makes a copy unless it is told to make a link.
case $OSTYPE in msys* | cygwin*) export MSYS=winsymlinks:nativestrict ;; esac
export HOME="$tmp/home"; mkdir -p "$HOME"
pass=0; fail=0

mk() { # mk <name> <origin url or ""> [CLAUDE.local.md content] -> prints repo dir
  local d="$tmp/$1"
  git init -q "$d"
  [ -n "$2" ] && git -C "$d" remote add origin "$2"
  [ -n "$3" ] && printf '%s\n' "$3" >"$d/CLAUDE.local.md"
  echo "$d"
}

json() { # json <command> <cwd> -> the input Claude Code hands a Bash-tool hook
  perl -MJSON::PP -e 'print JSON::PP->new->encode({ tool_input => { command => $ARGV[0] }, cwd => $ARGV[1] })' "$1" "$2"
}

run() { # run pre|post <cwd> <command>
  json "$3" "$2" | "$hook" "$1"
}

ok() { # ok <description> <condition result: 0 pass>
  if [ "$2" -eq 0 ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1"; fi
}

# What the hook decides before a command. Sets `got` to ask or allow, or to what went wrong:
# anything but a clean exit with either no output at all or a well-formed ask is neither.
decide() { # decide <cwd> <command>
  local out err code
  out=$(json "$2" "$1" | "$hook" 2>"$tmp/stderr"); code=$?
  err=$(<"$tmp/stderr")
  reason=""
  if [ "$code" -ne 0 ]; then got="exit $code ($err)"
  elif [ -n "$err" ]; then got="stderr ($err)"
  elif [ -z "$out" ]; then got=allow
  else
    reason=$(perl -MJSON::PP -e 'my $j = eval { JSON::PP->new->decode(join "", <STDIN>) }; my $h = ref $j eq "HASH" ? $j->{hookSpecificOutput} : undef;
      print "$h->{permissionDecision}\n$h->{permissionDecisionReason}" if ref $h eq "HASH" && $h->{hookEventName} eq "PreToolUse"' <<<"$out")
    got=${reason%%$'\n'*}; reason=${reason#*$'\n'}
    [ "$got" = ask ] || got="output ($out)"
  fi
}

check() { # check ask|allow <cwd> <command>
  decide "$2" "$3"
  [ "$got" = "$1" ]; ok "want $1, got $got: [$2] $3" $?
}

says() { # says <text> <cwd> <command>: it asks, and the reason holds the text
  decide "$2" "$3"
  [[ $got = ask && $reason == *"$1"* ]]; ok "want an ask whose reason holds '$1', got $got ($reason): [$2] $3" $?
}

own=$(mk own 'https://github.com/example-owner/a.git')
own_ssh=$(mk own_ssh 'git@github.com:example-owner/a.git')
own_sshurl=$(mk own_sshurl 'ssh://git@github.com/example-owner/a.git')
own_case=$(mk own_case 'https://github.com/Example-Owner/a.git')
own_yes=$(mk own_yes 'https://github.com/example-owner/a.git' 'Auto-review on push: yes')
own_boldyes=$(mk own_boldyes 'https://github.com/example-owner/a.git' '- Auto-review on push: **yes**. Copilot on every push.')
own_headno=$(mk own_headno 'https://github.com/example-owner/a.git' '## Auto-review on push: NO')
other=$(mk other 'https://github.com/someone-else/a.git')
other_no=$(mk other_no 'https://github.com/someone-else/a.git' 'Auto-review on push: no')
other_boldno=$(mk other_boldno 'git@github.com:someone-else/a.git' '- Auto-review on push: **no**. Checked 2026-10-12.')
other_not=$(mk other_not 'https://github.com/someone-else/a.git' 'Auto-review on push: not recorded yet')
lookalike=$(mk lookalike 'https://github.com/example-owner-x/a.git')
lookhost=$(mk lookhost 'https://github.com.evil.example/example-owner/a.git')
noorigin=$(mk noorigin '')
spaced=$(mk 'with space' 'https://github.com/someone-else/b.git' 'Auto-review on push: yes')
paren=$(mk 'dir (v2)' 'https://github.com/someone-else/c.git' 'Auto-review on push: yes')
fork=$(mk fork 'https://github.com/example-owner/f.git')
git -C "$fork" remote add upstream 'https://github.com/someone-else/f.git'
git -C "$fork" remote add mine 'git@github.com:another-owner/f.git'

# Repos under a listed owner with nothing recorded: no prompt.
check allow "$own" 'git push'
check allow "$own" 'git push -u origin feature'
check allow "$own_ssh" 'git push'
check allow "$own_sshurl" 'git push'
check allow "$own_case" 'git push'
check allow "$own" 'gh pr ready 12'
check allow "$other" "git -C $own push"
check allow "$other" "cd $own && git push"

# An explicit record wins over ownership, in any of the formats agents write.
check ask "$own_yes" 'git push'
check ask "$own_boldyes" 'git push'
check allow "$own_headno" 'git push'

# Repos under any other owner: the record decides, and no record asks.
check ask "$other" 'git push'
check ask "$own" "git -C $other push"
check allow "$other_no" 'git push'
check allow "$other_boldno" 'git push'
check ask "$other_not" 'git push'
check ask "$lookalike" 'git push'
check ask "$lookhost" 'git push'
check ask "$noorigin" 'git push'

# The owner list: any listed owner counts, and with no list every unrecorded repo asks.
another=$(mk another 'https://github.com/another-owner/a.git')
check allow "$another" 'git push'
[[ $(json 'git push' "$own" | PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS='' "$hook") == *'"ask"'* ]]; ok 'an empty owner list asks for an unrecorded repo' $?
[[ $(json 'git push' "$own" | env -u PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS "$hook") == *'"ask"'* ]]; ok 'an unset owner list asks for an unrecorded repo' $?

# Not a push: never asks, in a repo recorded yes. Text that only mentions one is not one.
check allow "$own_yes" 'git status'
check allow "$own_yes" 'git log --grep=push'
check allow "$own_yes" 'git stash push -m wip'
check allow "$own_yes" 'git config push.default simple'
check allow "$own_yes" 'gh pr create --fill'
check allow "$own_yes" 'gh pr view 12 --json isDraft'
check allow "$own_yes" 'gh pr ready --undo 12'
check allow "$own_yes" 'gh api repos/{owner}/{repo}/contents/README.md'
check allow "$own_yes" 'gh api repos/{owner}/{repo}/git/refs/heads/main'
check allow "$own_yes" "git commit -m 'docs: explain that \`git push\` asks'"
check allow "$own_yes" 'git commit -m "the git push guard reads quoted text as text"'
check allow "$own_yes" 'gh issue create --title "gh pr ready should ask"'
check allow "$own_yes" "gh pr create --title x --body 'Run \`git push\` and then \`gh pr ready\`.'"
check allow "$own_yes" 'echo git push'
check allow "$own_yes" 'grep -rn "git push" docs/'
check allow "$own_yes" 'git status # then git push'
check allow "$own_yes" $'cat > notes.md <<\'EOF\'\nrun this when done:\ngit push\nEOF'

# A push written another way, in a repo recorded yes: by a path, quoted, behind options or
# another command, inside a script handed to a shell, in a substitution, or over two lines.
check ask "$own_yes" '/usr/bin/git push'
check ask "$own_yes" '\git push'
check ask "$own_yes" '"git" push'
check ask "$own_yes" 'git --no-pager push'
check ask "$own_yes" 'git -c http.version=HTTP/1.1 push origin feature'
check ask "$own_yes" "bash -c 'git push'"
check ask "$own_yes" 'sh -lc "git push origin feature"'
check ask "$own_yes" $'bash <<\'EOF\'\ngit push\nEOF'
check ask "$own_yes" 'eval "git push"'
check ask "$own_yes" 'git push;git status'
check ask "$own_yes" '(git push)'
check ask "$own_yes" 'git push>/dev/null'
check ask "$own_yes" $'git \\\n  push origin feature'
check ask "$own_yes" 'out="$(git push 2>&1)"; echo "$out"'
check ask "$own_yes" 'echo `git push`'
check ask "$own_yes" 'gh pr create --title x --body "Run `git push` when done."'
check ask "$own_yes" 'sudo -u me git push'
check ask "$own_yes" 'op run -- git push'
check ask "$own_yes" 'time git push'
check ask "$own_yes" 'if git push; then echo ok; fi'
check ask "$own_yes" 'xargs -n1 git push origin < branches.txt'

# What moves a PR's branch on GitHub's side is a push too.
check ask "$own_yes" 'gh pr update-branch 12'
check ask "$own_yes" 'gh pr update-branch 12 --rebase'
check ask "$own_yes" 'gh api -X PUT repos/{owner}/{repo}/pulls/12/update-branch'
check ask "$own_yes" 'gh api -X PUT repos/{owner}/{repo}/pulls/$(gh pr view --json number -q .number)/update-branch'
check ask "$own_yes" 'gh api repos/{owner}/{repo}/merges -f base=feature -f head=main'
check ask "$own_yes" 'gh api -X PATCH repos/{owner}/{repo}/git/refs/heads/feature -f sha=abc'
check ask "$own_yes" 'gh api -X PUT repos/{owner}/{repo}/contents/README.md -f message=x -f content=abc -f branch=feature'
check ask "$own_yes" "gh api graphql -f query='mutation { updatePullRequestBranch(input: {pullRequestId: \"PR_1\"}) { clientMutationId } }'"
check ask "$own_yes" '/opt/homebrew/bin/gh pr ready 12'
check ask "$own_yes" 'gh pr -R example-owner/a ready 12'
check allow "$own" 'gh pr update-branch 12'
check allow "$own" 'gh api -X PUT repos/{owner}/{repo}/pulls/12/update-branch'
says '2 push / 1 ready-for-review' "$own_yes" 'gh pr update-branch 12 && git push && gh pr ready 12'

# The folder a push is aimed at, when its path holds a space or parentheses.
check ask "$own" "git -C \"$spaced\" push"
check ask "$own" "cd \"$spaced\" && git push"
check ask "$own" "cd '$spaced' && git push"
check ask "$own" "cd ${spaced// /\\ } && git push"
check ask "$own" "cd \"$paren\" && git push"

# Each push is judged by the repo it is aimed at, wherever it stands in the command.
check ask "$other_no" "git -C $own push && git -C $own_yes push"
check ask "$other_no" "git -C $own_yes push && git -C $own push"
check allow "$other" "git -C $own_yes status && git -C $own push"
check allow "$own_yes" "cd $own && git push"
check allow "$own_yes" "(cd $own && git push)"
check allow "$own_yes" "bash -c 'cd $own && git push'"
check ask "$own" "cd $own_yes && git push && cd $own && git push"
check allow "$own" "git -C $own_yes log --oneline; git push"
check ask "$own" 'cd ../own_yes && git push'
check ask "$own" "cd .. && cd own_yes && git push"
check ask "$own" "git -C $tmp -C own_yes push"
check ask "$own" "pushd $own_yes >/dev/null && git push"
check ask "$own" "if cd $own_yes; then git push; fi"
check ask "$own" "bash -c 'cd $own_yes && git push'"
check ask "$own" "eval cd $own_yes && git push"
check ask "$own" "time cd $own_yes && git push"
check ask "$own" "builtin cd $own_yes && git push"
check ask "$own" "CDPATH= cd $own_yes && git push"
check ask "$own" "case x in *) cd $own_yes ;; esac; git push"
check ask "$own" "env -C $own_yes git push"
check ask "$own" "f() { cd $own_yes && git push; }; f"
check ask "$own" "REPO=$own_yes; cd \"\$REPO\" && git push"
check ask "$own" "REPO=$own_yes; git -C \"\$REPO\" push"
check allow "$own_yes" "cd ~ ; cd $own && git push"
check allow "$own_yes" "cd $own && cd . && cd . && git push"
check allow "$own" 'cd "$(git rev-parse --show-toplevel)" && git push'
check ask "$own_yes" 'cd "$(git rev-parse --show-toplevel)" && git push'
check allow "$own" 'git -C "$(pwd)" push'
check ask "$own_yes" 'git -C "$PWD" push'
check allow "$own" 'mkdir -p build && cd build && make && cd .. && git push'

# A `cd` that does not reach the push leaves it where it was: one inside a closed group, a
# substitution, a pipeline, a script handed to another shell, a quoted text, a heredoc.
check ask "$own_yes" "(cd $own && git status) && git push"
check ask "$own_yes" "echo \$(cd $own && git rev-parse HEAD) && git push"
check ask "$own_yes" "x=\`cd $own && git rev-parse HEAD\`; git push"
check ask "$own_yes" "cd $own | cat; git push"
check ask "$own_yes" "bash -c 'cd $own && make' ; git push"
check ask "$own_yes" "ssh build 'cd $own && ./deploy.sh' && git push"
check ask "$own_yes" "tmux new -d 'cd $own && npm run dev' ; git push"
check ask "$own_yes" "echo \"cd $own first\" && git push"
check ask "$own_yes" "git commit -m \"cd $own before building\" && git push"
check ask "$own_yes" "trap 'cd $own' EXIT; git push"
check ask "$own_yes" "cat > setup.sh <<'EOF'
cd $own
EOF
git push"
check allow "$own" 'git commit -m "do cd first" && git push'
check allow "$own" "git commit -m 'docs: mention \`cd app\` in the readme' && git push"
check allow "$own" 'grep -q "cd build" Makefile && git push'
check allow "$own" 'echo "cd .." && git push'
check allow "$own" "docker exec app sh -c 'cd /app && npm test' && git push"

# It cannot tell which repo a push is aimed at: asks, whatever the repo it starts in.
check ask "$own" 'for d in a b; do git -C "$d" push; done'
check ask "$own" 'cd "$REPO" && git push'
check ask "$own" 'for d in a b; do cd "$d" && git push; done'
check ask "$own" 'cd `cat repo.txt` && git push'
check ask "$own" 'cd $(dirname "$0") && git push'
check ask "$own" 'cd - && git push'
check ask "$own" "cd $tmp/not-there && git push"
check ask "$own" "cd $tmp && git push"
check ask "$own" "git --git-dir=$own/.git push"
check ask "$own" "GIT_DIR=$own/.git git push"
check ask "$own" "export GIT_DIR=$own/.git; git push"
check ask "$own" 'find . -name .git -execdir git push \;'
check ask "$own" "find $tmp -maxdepth 2 -name .git -exec git -C {}/.. push \\;"
check ask "$own" "git submodule foreach 'git push'"
check ask "$own" 'git submodule foreach git push'
check ask "$own" "ssh build 'cd /srv/app && git push'"
check ask "$own" 'ssh build git push'
check ask "$own" $'ssh build <<\'EOF\'\ngit push\nEOF'
check ask "$own" "tmux send-keys 'git push' Enter"
# A command handed to one of Windows' shells is read as far as it reads like this shell's own:
# a push in it is asked about, since that shell's language is not followed.
check ask "$own" 'powershell -Command "git push"'
check ask "$own" 'powershell.exe -NoProfile -Command "cd sub; git push origin main"'
check ask "$own" 'powershell -NoProfile -Command git push'
check ask "$own" "pwsh -c 'git push'"
check ask "$own" 'cmd /c "git push"'
check ask "$own" 'cmd.exe /c git push'
check ask "$own" 'wsl git push'
check ask "$own" 'wsl.exe -e bash -c "git push"'
check ask "$own" '"C:\Windows\System32\WindowsPowerShell\v1.0\PowerShell.exe" -Command "git push"'
says 'it runs through powershell, a shell that cannot be read from here' "$own" 'powershell -Command "git push"'
says 'it runs through wsl' "$own" 'wsl.exe git push'
check allow "$own" 'powershell -Command "Get-ChildItem; git status"'
check allow "$own" 'powershell -File build.ps1'
check allow "$own" 'pwsh --version && git push'
# A program named the way Windows names it is that program: with .exe, in any case, and by a
# path written with backslashes.
check ask "$own_yes" 'git.exe push'
check ask "$own_yes" 'GIT.EXE push'
check ask "$own_yes" '/c/Program\ Files/Git/cmd/git.exe push origin main'
check ask "$own_yes" '"C:\Program Files\Git\cmd\git.exe" push'
check ask "$own_yes" 'gh.exe pr ready 5'
check ask "$own_yes" 'bash.exe -c "git push"'
check ask "$own_yes" 'powershell -Command "git.exe push"'
check ask "$own" 'ssh.exe build git push'
check allow "$own_yes" 'git.exe status'
check allow "$own" 'git.exe push'
check allow "$own_yes" 'ls notes.exe push'
check allow "$own" "GIT_DIR=$own_yes/.git git status; git push"
says 'Cannot tell which repo' "$own" 'for d in a b; do git -C "$d" push; done'
says 'inside a loop' "$own" 'for d in a b; do git -C "$d" push; done'
says 'Cannot tell which repo' "$own" "cd $tmp && git push"

# A push to a remote other than origin: an owner's standing says nothing about it.
check allow "$fork" 'git push origin feature'
check allow "$fork" 'git push -u origin feature'
check allow "$fork" 'git push mine feature'
check ask "$fork" 'git push upstream feature'
check ask "$fork" 'git push https://github.com/someone-else/a.git HEAD:feature'
check allow "$fork" 'git push https://github.com/Example-Owner/z.git HEAD:feature'
check ask "$fork" 'git push "$remote" feature'
check allow "$fork" "git push $tmp/bare.git main"
check allow "$other_no" 'git push upstream feature'
says 'the remote upstream' "$fork" 'git push upstream feature'
decide "$fork" 'git push https://x-access-token:secret-token@github.com/someone-else/a.git HEAD:feature'
[[ $got = ask && $reason != *secret-token* ]]; ok "a push to an address asks without repeating the address (got $got: $reason)" $?

# A subtree push goes to a repo of its own.
check allow "$own" 'git subtree push --prefix=sub https://github.com/example-owner/sub.git main'
check ask "$own" 'git subtree push --prefix=sub https://github.com/someone-else/sub.git main'
check ask "$other_no" 'git subtree push -P sub https://github.com/someone-else/sub.git main'
check ask "$own_yes" 'git subtree push --prefix=sub origin feature'
check allow "$own_yes" 'git subtree pull --prefix=sub https://github.com/someone-else/sub.git main --squash'

# A gh command that names its repo is judged by that name.
check ask "$own" 'gh pr ready 12 -R someone-else/a'
check ask "$own" 'gh pr ready 12 -Rsomeone-else/a'
check ask "$own" 'gh pr update-branch 12 --repo=someone-else/a'
check ask "$own" 'gh pr ready https://github.com/someone-else/a/pull/3'
check ask "$own" 'gh api -X PUT repos/someone-else/a/pulls/3/update-branch'
check ask "$own" 'GH_REPO=someone-else/a gh pr ready 12'
check ask "$own" 'gh pr ready 12 -R "$REPO"'
check allow "$other" 'gh pr ready 12 -R example-owner/a'
check allow "$other" 'gh pr ready 12 --repo=Example-Owner/a'
check allow "$other" 'gh api -X PUT repos/example-owner/a/pulls/3/update-branch'
check allow "$other" 'export GH_REPO=example-owner/a; gh pr ready 12'
check ask "$own_yes" 'gh pr ready 12 -R example-owner/a'
check ask "$own_yes" 'GH_REPO=example-owner/x gh pr list; gh pr ready 12'
check allow "$other_no" 'gh pr ready 12 -R someone-else/a'
check ask "$own_yes" $'gh pr ready 12\ngh pr list -R example-owner/b'
says 'Cannot tell which repo' "$own" 'gh pr ready 12 -R someone-else/a'

# A script handed to a shell is read even when part of it is a variable or a substitution: the
# rest of it still says what runs.
check ask "$own_yes" 'bash -c "git push origin $(git rev-parse --abbrev-ref HEAD)"'
check ask "$own_yes" 'sh -c "git push origin $BRANCH"'
check ask "$own_yes" 'eval "git push origin $BRANCH"'
check ask "$own_yes" 'zsh -c "git push origin $BRANCH"'
check ask "$own_yes" "bash -c \$'git push'"
check allow "$own" 'bash -c "git push origin $BRANCH"'
check ask "$own" 'bash -c "cd $DIR && git push"'
check ask "$own" 'ssh host "cd $DIR && git push"'
check ask "$own" "su - deploy -c 'git push'"
check ask "$own" "docker exec app sh -c 'git push'"
says 'through docker' "$own" "docker exec app sh -c 'git push'"
check allow "$own_yes" 'bash -c "echo $BRANCH"'

# A `cd` that runs only under a condition: past it the command may be in either folder, and
# each is judged. Inside its own && chain the folder is the one it went to.
check ask "$other_no" "if [ -d $own_yes ]; then cd $own_yes; else cd $own; fi; git push"
check allow "$other_no" "if [ -d $own ]; then cd $own; else cd $own_headno; fi; git push"
check ask "$own" "cd $own_yes 2>/dev/null || cd $own; git push"
# Behind ||, a `cd` runs only where what came before it failed. A `cd` that failed left the
# shell where it was, so the next one starts from there and not from where the first led; any
# other command may have failed in the folder the chain had reached. Behind nothing but a `cd`
# into a folder that is there, it does not run at all.
check allow "$tmp" "cd own || cd other_no; git push"
check allow "$tmp" "cd own 2>/dev/null || cd other_no || cd own_headno; git push"
check allow "$tmp" "cd own || cd own_yes; git push"
check ask "$tmp" "cd not-there-at-all || cd own_yes; git push"
check allow "$tmp" "[ -d own ] && cd own || cd other_no; git push"
check ask "$tmp" "[ -d own ] && cd own || cd own_yes; git push"
check allow "$tmp" "pushd own || pushd other_no; git push"
says 'not there (cd other_no)' "$tmp" "cd own && make || cd other_no; git push"
check allow "$tmp" "cd own || exit 1; git push"
check allow "$tmp" "cd own || { echo 'no such folder'; exit 1; }; git push"
# Any other command behind || means the `cd` before it may have failed, where the folder it
# goes to is not there to be seen: what follows may run in the folder before it, unless that
# command ends the shell. A `cd` into a folder that is there does not fail.
mkdir -p "$own/pkg" "$own/lib"
check ask "$own_yes" "cd $own/not-there-at-all || true; git push"
check ask "$own_yes" "cd \"\$SOMEWHERE\" || echo 'no such folder'; git push"
check allow "$own_yes" "cd $own || true; git push"
check allow "$own_yes" "cd $own && npm test || echo failed; git push"
check allow "$own" "cd pkg && npm run lint || true; cd ..; git add -A; git commit -qm lint; git push"
check allow "$own" "cd pkg && npm test || true; cd - >/dev/null; git push"
check allow "$own_yes" "cd $own || exit 1; git push"
check allow "$own_yes" "cd $own || return 1; git push"
check allow "$own_yes" "cd $own || { echo 'no such folder' >&2; exit 1; }; git push"
check allow "$own_yes" "git pull --rebase || true; cd $own; git push"
# After `continue` or `break` the rest of the loop's commands do not run; the folder the `cd`
# failed in counts once the loop is over.
mkdir -p "$own/pkg" "$own/lib"
check allow "$own" 'while read -r d; do cd "$d" || continue; git add -A .; cd - >/dev/null; done <<< "pkg"; git commit -qm x; git push'
check allow "$own" 'for d in pkg lib; do cd "$d" || continue; git push; cd ..; done'
check ask "$own_yes" "for d in $own; do cd \"\$d\" || break; done; git push"
check ask "$own" "[ -d x ] && cd $own_yes; git push"
check allow "$other_no" "[ -d x ] && cd $own; git push"
check ask "$own_yes" "false && cd $own; git push"
check allow "$own_yes" "[ -d $own ] && cd $own && git push"
check allow "$own_yes" "if cd $own; then git push; fi"
check ask "$own" "if [ -n \"\$x\" ]; then cd $own_yes; fi; git push"
check ask "$own" "case \$x in a) cd $own_yes ;; b) cd $own ;; esac; git push"
check ask "$own_yes" "(case x in x) cd $own;; esac); git push"
check ask "$own" "for i in 1 2; do git push; cd $own_yes; done"
check ask "$own_yes" "cd $own & wait; git push"
check ask "$own_yes" "{ cd $own; } | cat; git push"
check allow "$own_yes" "{ cd $own; }; git push"
many="[ -d x ] && cd $own_ssh; [ -d x ] && cd $own_sshurl; [ -d x ] && cd $own_case; [ -d x ] && cd $own_headno"
check allow "$own" "$many; git push"
says 'more conditions than can be followed' "$own" "$many; [ -d x ] && cd $another; [ -d x ] && cd $fork; [ -d x ] && cd $other_no; [ -d x ] && cd $other_boldno; git push"

# A function runs where it is called, and only if it is.
check ask "$own" "f() { git push; }; cd $own_yes && f"
check allow "$own_yes" "f() { git push; }; cd $own && f"
check allow "$own_yes" 'f() { git push; }; echo defined'
check ask "$own_yes" 'function g { git push; }; g'
check ask "$own_yes" 'k() (git push); k'
check ask "$own_yes" "f() { cd $own; }; git push"
check allow "$own_yes" "f() { cd $own; }; f; git push"
check ask "$own_yes" "k() (cd $own); k; git push"
check ask "$own_yes" 'f() { f; git push; }; f'

# pushd and popd: a popd goes back to where the pushd before it was made.
check allow "$own" "pushd $own >/dev/null && popd && git push"
check allow "$own" "pushd $own_yes >/dev/null; popd >/dev/null; git push"
check ask "$own_yes" "pushd $own >/dev/null; git push; popd >/dev/null; git push"
check allow "$own" "pushd $own_headno >/dev/null; pushd $own_yes >/dev/null; popd; git push"
check ask "$own_yes" "pushd $own >/dev/null; pushd >/dev/null; git push"
check ask "$own_yes" 'popd; git push'
check ask "$own" 'pushd +1 && git push'

# The environment a command is given, also behind `env`.
check ask "$own" 'env GH_REPO=someone-else/yes gh pr ready 12'
check ask "$own" "env GIT_DIR=$own_yes/.git git push"
check allow "$other" 'env GH_REPO=example-owner/x gh pr ready 12'

# A heredoc whose closing word is unquoted has its substitutions run; one that is quoted is
# text. A heredoc for a shell is a script either way, also with its lines indented by tabs.
check ask "$own_yes" $'cat > notes.md <<EOF\nstate: `git push`\nEOF'
check ask "$own_yes" $'cat > notes.md <<EOF\nstate: $(git push 2>&1)\nEOF'
check allow "$own_yes" $'cat > notes.md <<\'EOF\'\nstate: `git push`\nEOF'
check allow "$own_yes" $'cat > notes.md <<EOF\nstate: \\`git push\\`\nEOF'
check ask "$own_yes" $'bash <<-EOF\n\tgit push\n\tEOF'
check allow "$own_yes" $'cat <<-\'EOF\'\n\tgit push\n\tEOF'
check ask "$own" $'cat <<-EOF\n\ttext\n\tEOF\ncd '"$own_yes"' && git push'
check ask "$own_yes" $'cat <<EOF\ngit push'

# A file the command writes and then runs is the text it was given.
check ask "$own_yes" $'cat > q.sh <<\'EOF\'\ngit push\nEOF\nbash q.sh'
check ask "$own_yes" $'cat > q.sh <<\'EOF\'\ngit push\nEOF\nchmod +x q.sh && ./q.sh'
check ask "$own_yes" $'cat > q.sh <<\'EOF\'\ngit push\nEOF\nsource q.sh'
check ask "$own_yes" "echo 'git push' > q.sh; sh q.sh"
check ask "$own_yes" "echo 'git push' | tee q.sh; sh ./q.sh"
check allow "$own_yes" $'cat > q.sh <<\'EOF\'\ngit push\nEOF\ncat q.sh'
check allow "$own_yes" $'cat > q.sh <<\'EOF\'\ncd '"$own"$'\nEOF\nbash q.sh; git status'
check allow "$own_yes" $'cat > q.sh <<\'EOF\'\ncd '"$own"$'\nEOF\n. q.sh; git push'

# Text that reaches a shell through a pipe or on standard input is a script.
check ask "$own_yes" 'echo "git push" | bash'
check ask "$own_yes" "printf 'git push\\n' | sh"
check ask "$own_yes" $'cat <<EOF | bash\ngit push\nEOF'
check ask "$own_yes" "bash -s <<< 'git push'"
check ask "$own_yes" "source /dev/stdin <<< 'git push'"
check allow "$own_yes" 'echo "git push" | cat'
check ask "$own_yes" "echo 'git push' > x.sh; cat x.sh | bash"
check ask "$own_yes" "echo 'git push' > x.sh; cat x.sh y.sh | bash"
check allow "$own_yes" 'echo "git push" | bash -c "cat"'

# A push however its words are put together.
check ask "$own_yes" "git pu''sh"
check ask "$own_yes" 'git "pu"sh'
check ask "$own_yes" 'git pu\sh'
check ask "$own_yes" 'GIT push'
check ask "$own_yes" 'CMD="git push origin feature"; $CMD'
check ask "$own_yes" 'GIT=${GIT:-git}; $GIT push'
check ask "$own_yes" '$(command -v git) push'
check ask "$own_yes" '"$(which git)" push'
check ask "$own_yes" "trap 'git push' EXIT"
check ask "$own_yes" "gh api graphql -f query='mutation { createCommitOnBranch(input: {}) { commit { oid } } }'"
check allow "$own_yes" ': git push'
check allow "$own_yes" 'git status; : git push'

# A push that sends nothing.
check allow "$own_yes" 'git push --dry-run'
check allow "$own_yes" 'git push -n origin main'
check allow "$own_yes" 'git push --help'
check ask "$own_yes" 'git push origin next'

# Arithmetic is no command, and a << inside it opens no heredoc.
check ask "$own_yes" $'(( n = 1 << 2 ))\ngit push'
check ask "$own_yes" $'echo $(( 1 << 2 ))\ngit push'
check ask "$own_yes" $'x=$(( (1 + 2) << 3 )); git push'
check allow "$own_yes" '((git push))'
check ask "$own_yes" '((git push) )'

# A link in the path: `cd` leaves a link by the way it came in, a program by the folder the
# link points to.
mkdir -p "$own_yes/sub"; ln -s "$own_yes/sub" "$own/link"
check allow "$own" "cd $own/link/.. && git push"
check ask "$own" "git -C $own/link/.. push"
check ask "$own" "cd -P $own/link && cd .. && git push"
check ask "$own" "env -C $own/link/.. git push"

# A submodule is a repo of its own: a push from inside it is judged by its own origin.
super=$(mk super 'https://github.com/example-owner/s.git')
git init -q "$tmp/subsrc" && git -C "$tmp/subsrc" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m seed
git -C "$super" -c protocol.file.allow=always submodule --quiet add "$tmp/subsrc" vendor 2>/dev/null
git -C "$super/vendor" remote set-url origin 'https://github.com/someone-else/v.git'
check allow "$super" 'git push'
check ask "$super" 'cd vendor && git push'
says 'not recorded for vendor' "$super" 'cd vendor && git push'

# What a variable holds is read off only where the text settles it.
check ask "$own" "d=$own; d=\$(cat x); cd \"\$d\" && git push"
check ask "$own" "d=$own; for d in $own_yes; do :; done; cd \"\$d\" && git push"
check ask "$own_yes" "(d=$own); cd \"\$d\" && git push"
check ask "$own" "d=$own; read -r d < list.txt; cd \"\$d\" && git push"
check ask "$own" "d=$own_yes; false && d=$own; cd \"\$d\" && git push"
check allow "$own_yes" "cd $own_yes && d=$own && cd \"\$d\" && git push"
check ask "$own" "f() { d=$own; }; d=$own_yes; cd \"\$d\" && git push"
check allow "$own_yes" "d=$own; d+=/. ; cd \"\$d\" && git push"
check allow "$own_yes" "arr=(git push); echo \"\${arr[@]}\""

# A push to a repo on this machine reaches no bot: allowed, whatever is recorded.
git init -q --bare "$tmp/bare.git"
git clone -q "$tmp/bare.git" "$tmp/localclone" 2>/dev/null
check allow "$tmp/localclone" 'git push'
check allow "$tmp/localclone" 'git push origin main'
check allow "$own_yes" "git push $tmp/bare.git main"
check allow "$own_yes" 'git push ../bare.git main'
check allow "$own_yes" "git push file://$tmp/bare.git main"
check allow "$own_yes" "git remote add backup $tmp/bare.git && git push backup main"
check ask "$own_yes" 'git push origin main'
check ask "$own_yes" 'git push "$REMOTE" main'
# A branch set to push somewhere other than origin goes there.
git -C "$tmp/localclone" remote add hub 'https://github.com/someone-else/z.git'
git -C "$tmp/localclone" config "branch.$(git -C "$tmp/localclone" symbolic-ref --short HEAD).pushRemote" hub
check ask "$tmp/localclone" 'git push'
check allow "$tmp/localclone" 'git push origin main'
git -C "$tmp/localclone" config --unset "branch.$(git -C "$tmp/localclone" symbolic-ref --short HEAD).pushRemote"
git -C "$tmp/localclone" config remote.pushDefault hub
check ask "$tmp/localclone" 'git push'
git -C "$tmp/localclone" config --unset remote.pushDefault

# A repo the command itself makes is judged by what the command says of it: where it is
# cloned from, the remote it is given, the repo a worktree is added from.
check allow "$tmp" 'git clone https://github.com/example-owner/zz.git zz && cd zz && git commit --allow-empty -m x && git push'
check allow "$tmp" 'git clone https://github.com/example-owner/thing.git && cd thing && git push'
check ask "$tmp" 'git clone https://github.com/someone-else/zz.git zz2 && cd zz2 && git push'
says 'not recorded for zz2' "$tmp" 'git clone https://github.com/someone-else/zz.git zz2 && cd zz2 && git push'
check allow "$tmp" 'gh repo clone example-owner/thing2 && cd thing2 && git push'
check ask "$tmp" 'gh repo clone someone-else/thing3 && cd thing3 && git push'
check allow "$tmp" 'mkdir newrepo && cd newrepo && git init -q && git remote add origin git@github.com:example-owner/n.git && git push -u origin main'
check ask "$tmp" 'mkdir newrepo2 && cd newrepo2 && git init -q && git remote add origin git@github.com:someone-else/n.git && git push -u origin main'
check ask "$tmp" 'mkdir newrepo3 && cd newrepo3 && git init -q && git push'
check allow "$tmp" 'git init -q --bare b2.git && git clone -q b2.git w2 && cd w2 && git commit --allow-empty -m x && git push origin main'
check ask "$own_yes" 'git worktree add ../wt-new -b side && cd ../wt-new && git push -u origin side'
check allow "$own" 'git worktree add ../wt-new2 -b side && cd ../wt-new2 && git push -u origin side'
check ask "$own_yes" 'mkdir -p build-new && cd build-new && git push'
check allow "$own" 'mkdir -p build-new && cd build-new && git push'
check ask "$tmp" 'mkdir -p plain-new && cd plain-new && git push'
check allow "$own" 'cd "$(mktemp -d)" && git init -q && git remote add origin git@github.com:example-owner/n.git && git push -u origin main'
check ask "$own" 'cd "$(mktemp -d)" && git init -q && git remote add origin git@github.com:someone-else/n.git && git push -u origin main'
check ask "$own" 'cd "$(mktemp -d)" && git push'
check allow "$own" 'd=$(mktemp -d); git init -q --bare "$d/r.git"; git clone -q "$d/r.git" "$d/w" 2>/dev/null; cd "$d/w"; git commit -q --allow-empty -m one; git push -q origin HEAD'
check allow "$own" 'work=$(mktemp -d) && git clone -q . "$work/copy" && cd "$work/copy" && git checkout -q -b try && git push -q origin try'
check ask "$own_yes" 'd=$(mktemp -d); git clone -q https://github.com/example-owner/q.git "$d/w"; cd "$d/w"; git push'

# A `cd` under a condition, then a `cd` that may fail from the folder the command is in if the
# first did not run: that folder is not there, so the guard cannot tell, and asks.
check allow "$own_yes" "cd $tmp && git init -q --bare o.git && git clone -q o.git seedling && cd seedling && git push -q origin main"
mkdir "$own/only-here" "$own/unpacked"
check ask "$own_yes" "[ -d x ] && cd $own; cd unpacked && git push"
check allow "$own" "[ -d x ] && cd $own_headno; cd . && git push"
check ask "$own" "cd $tmp/not-there && git push"
# A group is a shell of its own: what is first in it runs whenever the group runs, also in a loop.
check allow "$own_yes" "for r in 1 2; do (cd $own && git push); done"
check allow "$own_yes" "for r in 1 2; do out=\$(cd $own && git push 2>&1); done"
check ask "$own" "for r in 1 2; do (cd $own_yes && git push); done"
check allow "$own_yes" "for r in 1 2; do cd $own && git push; done"
check ask "$own_yes" "for r in 1 2; do git push; cd $own; done"

# A sweep too long to follow one by one: asks.
sweep=$(printf "git -C $own push; %.0s" 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25)
check ask "$own" "$sweep"
says 'more than 20 push' "$own" "$sweep"

# A command too long, or nested too deep, to be followed: asks, and says which.
big=$(perl -e 'print "echo a line of filler text, nothing more\n" x 7000')
check ask "$own" "${big}git push"
says 'too long to be followed' "$own" "${big}git push"
check allow "$own" "${big}git status"
deep=$(perl -e 'print "( " x 300, "git push", " )" x 300')
says 'nested too deep' "$own" "$deep"

# Very large commands are judged like any other, and without a wait.
nl=$'\n'
filler=$(printf 'echo "the push is ready (really) and cd is a word"\n%.0s' $(seq 1 1500))$nl
steps=$(printf 'cd . && git status\n%.0s' $(seq 1 1500))$nl
pushes=$(printf 'git push\n%.0s' $(seq 1 3000))
# Counted in processor time, which a busy machine does not stretch.
cpu() { times >"$tmp/times"; cpu=$(awk 'NR == 2 { n = 0; for (i = 1; i <= 2; i++) { split($i, p, /[ms]/); n += p[1] * 60 + p[2] } printf "%d", n }' "$tmp/times"); }
cpu; began=$cpu
check ask "$own_yes" "${filler}git push"
check allow "$own" "${filler}git push"
check ask "$own" "${filler}cd $own_yes && git push"
check allow "$own" "${steps}git push"
check ask "$own_yes" "${steps}git push"
check ask "$own_yes" "$pushes"
cpu
[ $((cpu - began)) -le 6 ]; ok "six commands of ${#filler} characters and more are judged in $((cpu - began))s of processor time" $?

# Post mode: a Copilot review request after the push records "yes".
bin="$tmp/bin"; mkdir -p "$bin"
cat >"$bin/gh" <<'EOF'
#!/bin/bash
echo "$*" >>"$GH_CALLS"
case "$1 $2" in
  'pr list') echo 7 ;;
  'api --paginate') cat "$FAKE_TIMELINE" ;;
esac
EOF
chmod +x "$bin/gh"
export GH_CALLS="$tmp/gh-calls"
hit="$tmp/hit.json"; miss="$tmp/miss.json"; late="$tmp/late.json"; pages="$tmp/pages.json"
echo '[{"event":"review_requested","requested_reviewer":{"login":"Copilot"},"created_at":"2026-10-20T10:00:30Z"}]' >"$hit"
echo '[]' >"$miss"
echo '[{"event":"review_requested","requested_reviewer":{"login":"Copilot"},"created_at":"2026-10-20T10:02:00Z"},{"event":"review_requested","requested_reviewer":{"login":"a-person"},"created_at":"2026-10-20T10:00:30Z"},{"event":"labeled","created_at":"2026-10-20T10:00:30Z"},{"event":"review_requested","requested_reviewer":null,"created_at":"2026-10-20T10:00:30Z"}]' >"$late"
echo '[{"event":"labeled","created_at":"2026-10-20T09:00:00Z"}][{"event":"review_requested","requested_reviewer":{"login":"copilot-pull-request-reviewer[bot]"},"created_at":"2026-10-20T10:01:59Z"}]' >"$pages"

post() { # post <timeline file> <cwd> <command>
  : >"$GH_CALLS"
  FAKE_TIMELINE=$1 PATH="$bin:$PATH" PR_PUSH_GUARD_FOREGROUND=1 PR_PUSH_GUARD_DELAY=0 \
    PR_PUSH_GUARD_SINCE=2026-10-20T10:00:00Z run post "$2" "$3" >/dev/null
}

p_own=$(mk p_own 'https://github.com/example-owner/a.git')
post "$hit" "$p_own" 'git push origin feature'
grep -qx 'Auto-review on push: yes' "$p_own/CLAUDE.local.md"; ok 'post: listed owner + unrecorded + hit writes yes' $?
grep -qxF CLAUDE.local.md "$p_own/.git/info/exclude"; ok 'post: a CLAUDE.local.md it creates is excluded from git' $?
grep -q -- '--head feature' "$GH_CALLS"; ok 'post: the branch asked about is the one pushed' $?
check ask "$p_own" 'git push'

p_bold=$(mk p_bold 'https://github.com/example-owner/a.git' '- Auto-review on push: **no**. Checked 2026-10-12.')
post "$hit" "$p_bold" 'git push origin feature'
grep -q 'Auto-review on push: \*\*yes\*\*\. Checked' "$p_bold/CLAUDE.local.md"; ok 'post: a bold no is flipped in place' $?
[ "$(grep -ic 'auto-review on push:' "$p_bold/CLAUDE.local.md")" -eq 1 ]; ok 'post: flipping in place adds no second record' $?
check ask "$p_bold" 'git push'

p_prose=$(mk p_prose 'https://github.com/example-owner/a.git' 'This repository does **not** auto-review on push.')
post "$hit" "$p_prose" 'git push origin feature'
check ask "$p_prose" 'git push'

p_miss=$(mk p_miss 'https://github.com/example-owner/a.git')
post "$miss" "$p_miss" 'git push origin feature'
[ ! -e "$p_miss/CLAUDE.local.md" ]; ok 'post: no hit leaves a listed owner'"'"'s repo unrecorded' $?
grep -q 'api --paginate' "$GH_CALLS"; ok 'post: and it did look at the PR'"'"'s timeline' $?

p_late=$(mk p_late 'https://github.com/example-owner/a.git')
post "$late" "$p_late" 'git push origin feature'
[ ! -e "$p_late/CLAUDE.local.md" ]; ok 'post: a request two minutes on, one for a person, and other events are no hit' $?

early="$tmp/early.json"
echo '[{"event":"review_requested","requested_reviewer":{"login":"Copilot"},"created_at":"2026-10-20T09:59:59Z"}]' >"$early"
p_early=$(mk p_early 'https://github.com/example-owner/a.git')
post "$early" "$p_early" 'git push origin feature'
[ ! -e "$p_early/CLAUDE.local.md" ]; ok 'post: a request made before the push is no hit' $?

p_pages=$(mk p_pages 'https://github.com/example-owner/a.git')
post "$pages" "$p_pages" 'git push origin HEAD:refs/heads/feature'
grep -qx 'Auto-review on push: yes' "$p_pages/CLAUDE.local.md" 2>/dev/null; ok 'post: a hit on a later page of the timeline counts' $?
grep -q -- '--head feature' "$GH_CALLS"; ok 'post: a refspec names the branch it lands on' $?

p_other=$(mk p_other 'https://github.com/someone-else/a.git')
post "$hit" "$p_other" 'git push origin feature'
[ ! -e "$p_other/CLAUDE.local.md" ]; ok 'post: an unrecorded repo under another owner is left for the agent to record' $?

p_caps=$(mk p_caps 'https://github.com/example-owner/a.git' 'AUTO-REVIEW ON PUSH: no')
post "$hit" "$p_caps" 'git push origin feature'
grep -qx 'AUTO-REVIEW ON PUSH: yes' "$p_caps/CLAUDE.local.md"; ok 'post: a record in any capitals is flipped in place' $?
[ "$(grep -ic 'auto-review on push:' "$p_caps/CLAUDE.local.md")" -eq 1 ]; ok 'post: a capitalised record gets no second record' $?

p_far=$(mk p_far 'https://github.com/example-owner/a.git')
post "$hit" "$other" "git -C $own_yes status && git -C $p_far push origin feature"
grep -qx 'Auto-review on push: yes' "$p_far/CLAUDE.local.md" 2>/dev/null; ok 'post: the repo watched is the one the push is aimed at' $?
[ ! -e "$other/CLAUDE.local.md" ]; ok 'post: and not the one the session stands in' $?

p_var=$(mk p_var 'https://github.com/example-owner/a.git')
post "$hit" "$p_var" 'git -C "$d" push origin feature'
[ ! -e "$p_var/CLAUDE.local.md" ]; ok 'post: a push whose repo cannot be told records nothing' $?

p_text=$(mk p_text 'https://github.com/example-owner/a.git')
post "$hit" "$p_text" 'echo "git push origin feature"'
[ ! -e "$p_text/CLAUDE.local.md" ] && [ ! -s "$GH_CALLS" ]; ok 'post: text that mentions a push asks GitHub nothing and records nothing' $?

# The input is read as the JSON it is: escaped characters, other keys, any order.
raw() { # raw <json text> -> ask, allow, or what went wrong
  local out code
  out=$(printf '%s' "$1" | "$hook" 2>/dev/null); code=$?
  if [ "$code" -ne 0 ]; then echo "exit $code"
  elif [ -z "$out" ]; then echo allow
  elif [[ $out == *'"permissionDecision":"ask"'* ]]; then echo ask
  else echo "output $out"; fi
}
got=$(raw '{"tool_input":{"command":"git \u0070ush"},"cwd":"'"$own_yes"'"}')
[ "$got" = ask ]; ok "a letter written as an escape is read as the letter (got $got)" $?
got=$(raw '{"cwd":"'"$own_yes"'","n":[1,-2.5e3,true,false,null,{"a":[]},"x"],"tool_input":{"description":"d","command":"echo \"a\\\\b\" \ud83d\ude00\ngit push"}}')
[ "$got" = ask ]; ok "other keys, nested values, escaped quotes, a newline and a character past the basic plane are read (got $got)" $?
got=$(raw '{"tool_input":{"command":"echo \"git push\""},"cwd":"'"$own_yes"'"}')
[ "$got" = allow ]; ok "an escaped quote stays a quote: quoted text is not a push (got $got)" $?
got=$(raw '{"tool_input":{"command":"git push"},"cwd":"'"$own_yes"'"} and more')
[ "$got" = 'exit 2' ]; ok "text after the JSON value blocks (got $got)" $?
got=$(raw '{"tool_input":{"command":"git push')
[ "$got" = 'exit 2' ]; ok "JSON cut short blocks (got $got)" $?

# What it cannot read blocks loudly instead of letting every push through: no perl, no input,
# input that is not the JSON a hook is handed.
err=$(echo '{}' | PATH=/var/empty /bin/bash "$hook" 2>&1 >/dev/null); code=$?
[ "$code" -eq 2 ] && [[ $err == *'perl is required'* ]]; ok "no perl: exit 2 with a message (got $code: $err)" $?
err=$("$hook" </dev/null 2>&1 >/dev/null); code=$?
[ "$code" -eq 2 ] && [[ $err == *'no hook input'* ]]; ok "no input: exit 2 with a message (got $code: $err)" $?
err=$(echo 'git push, but not as JSON' | "$hook" 2>&1 >/dev/null); code=$?
[ "$code" -eq 2 ] && [[ $err == *'could not be read as JSON'* ]]; ok "input that is not JSON: exit 2 with a message (got $code: $err)" $?
err=$(echo '["git push"]' | "$hook" 2>&1 >/dev/null); code=$?
[ "$code" -eq 2 ] && [[ $err == *'could not be read as JSON'* ]]; ok "input that is JSON of the wrong shape: exit 2 with a message (got $code: $err)" $?
out=$(echo '{"tool_input":{"file_path":"/x/push"}}' | "$hook" 2>&1); code=$?
[ "$code" -eq 0 ] && [ -z "$out" ]; ok "input without a command: passes in silence (got $code: $out)" $?

# Nor can anything around it cut it short: options and a start-up file handed to bash through
# the environment, modules handed to perl, a temp folder that cannot be written, a NUL byte, a
# closed output, a program that is not there, a fault inside the program.
got=$(json 'git push' "$own_yes" | env SHELLOPTS=errexit "$hook" 2>/dev/null); code=$?
[ "$code" -eq 0 ] && [[ $got == *'"ask"'* ]]; ok "SHELLOPTS=errexit in the environment: still asks (got $code)" $?
got=$(json 'git push' "$own_yes" | env SHELLOPTS=noexec "$hook" 2>/dev/null); code=$?
[ "$code" -eq 0 ] && [[ $got == *'"ask"'* ]]; ok "SHELLOPTS=noexec in the environment: still asks (got $code)" $?
echo 'exit 0' >"$tmp/bash-env"
got=$(json 'git push' "$own_yes" | BASH_ENV="$tmp/bash-env" "$hook" 2>/dev/null); code=$?
[ "$code" -eq 0 ] && [[ $got == *'"ask"'* ]]; ok "a BASH_ENV file that exits: still asks (got $code)" $?
mkdir -p "$tmp/perl-lib"; echo 'exit 0;' >"$tmp/perl-lib/strict.pm"
got=$(json 'git push' "$own_yes" | PERL5LIB="$tmp/perl-lib" PERL5OPT="-I$tmp/perl-lib" "$hook" 2>/dev/null); code=$?
[ "$code" -eq 0 ] && [[ $got == *'"ask"'* ]]; ok "a strict.pm planted through PERL5LIB: still asks (got $code)" $?
got=$(json 'git push' "$own_yes" | TMPDIR="$tmp/no-such-folder" "$hook" 2>/dev/null); code=$?
[ "$code" -eq 0 ] && [[ $got == *'"ask"'* ]]; ok "a temp folder that is not there: still asks (got $code)" $?
err=$(printf '{"tool_input":{"command":"echo a\0git push"},"cwd":"%s"}' "$own_yes" | "$hook" 2>&1 >/dev/null); code=$?
[ "$code" -eq 2 ] && [[ $err == *'NUL byte'* ]]; ok "a NUL byte in the input: exit 2 with a message (got $code: $err)" $?
json 'git push' "$own_yes" | "$hook" >&- 2>/dev/null; code=$?
[ "$code" -eq 2 ]; ok "an answer that cannot be written: exit 2 (got $code)" $?
mkdir -p "$tmp/alone"; cp "$hook" "$tmp/alone/"
err=$(json 'git push' "$own_yes" | "$tmp/alone/pr-push-guard.sh" 2>&1 >/dev/null); code=$?
[ "$code" -eq 2 ] && [[ $err == *'its program'*'is missing'* ]]; ok "the program not beside it: exit 2 with a message (got $code: $err)" $?
err=$(json 'git push' "$own_yes" | perl -e 'BEGIN { *CORE::GLOBAL::readline = sub { die "a fault\n" } } do $ARGV[0]' "${hook%.sh}.pl" 2>&1 >/dev/null); code=$?
[ "$code" -eq 2 ] && [[ $err == *'could not read the command: a fault'* ]]; ok "a fault inside the program: exit 2 with a message (got $code: $err)" $?

# --- more of what the reader follows -----------------------------------------------------------

# Each branch of an `if`, and each arm of a `case`, starts where its test left the shell. With
# an `else`, one branch always runs, so the folder before the `if` is no longer one of them.
check allow "$own" "if [ -n \"\$x\" ]; then cd pkg; else cd lib; fi; git push"
check allow "$own" "if [ -n \"\$x\" ]; then cd pkg; elif [ -n \"\$y\" ]; then cd lib; fi; git push"
check allow "$own" "case \$x in a) cd pkg ;; b) cd lib ;; esac; git push"
check allow "$own_yes" "if [ -n \"\$x\" ]; then cd $own; elif [ -n \"\$y\" ]; then cd $own_headno; else cd $other_no; fi; git push"
check ask "$own_yes" "if [ -n \"\$x\" ]; then cd $own; elif [ -n \"\$y\" ]; then cd $own_headno; fi; git push"
check allow "$own_yes" "if [ -d x ]; then cd $own; git push; fi"
check allow "$own" "if [ -d x ]; then cd $own_yes; else git push; fi"
check allow "$own" "case \$x in a) cd $own_yes ;; b) git push ;; esac"
check ask "$own" "while read -r line; do cd $own_yes; done < list.txt; git push"

# A loop over a short list of folders runs its commands in each of them.
check allow "$own" 'for d in pkg lib; do cd "$d"; git push; cd ..; done'
check ask "$own" "for d in pkg $own_yes; do cd \"\$d\" && git push; cd \"$own\"; done"

# A folder kept in a variable is the one the shell was in when it was kept; `cd -` and $OLDPWD
# go back to the folder before the last `cd`; the top of a repo is asked of git.
check allow "$own" "here=\$(pwd); cd $own_yes; cd \"\$here\"; git push"
check allow "$own" "here=\$PWD; cd $own_yes; cd \"\$here\" && git push"
check allow "$own" "here=\`pwd\`; cd $own_yes; cd \"\$here\"; git push"
check ask "$own_yes" "here=\$(pwd); cd $own; cd \"\$here\"; git push"
check allow "$own" "cd $own_yes && cd \"\$OLDPWD\" && git push"
check allow "$own" "cd $own_yes; cd - >/dev/null; git push"
check ask "$own_yes" "cd $own; cd -; git push"
check allow "$own" "pushd $own_yes >/dev/null; popd >/dev/null; git push"
check allow "$own/pkg" 'cd "$(git rev-parse --show-toplevel)" && git push'
check allow "$own/pkg" 'top=$(git rev-parse --show-toplevel); cd "$top/lib" && git push'
check allow "$own/pkg" 'cd "$(git rev-parse --show-cdup)" && git push'
check ask "$own_yes/sub" 'cd "$(git rev-parse --show-toplevel)" && git push'

# A variable the command sets is read; one it does not set stands for its ${NAME:-word}.
check ask "$own" "d=$own_yes; cd \"\$d\" && git push"
check allow "$own_yes" "d=$own; cd \"\$d\" && git push"
check allow "$own_yes" "f() { local d=$own; cd \"\$d\" && git push; }; f"
check allow "$own_yes" "declare d=$own; cd \"\$d\"; git push"
check allow "$own_yes" "d=\$(echo $own); cd \"\$d\" && git push"
check allow "$own_yes" "cd \"\${PPG_NOT_SET:-$own}\" && git push"
check ask "$own" "cd \"\${PPG_NOT_SET:-$own_yes}\" && git push"
check ask "$own" "cd \"\${PPG_NOT_SET:=$own_yes}\" && git push"
check allow "$own" "cd \"\${PPG_NOT_SET:+$own_yes}\"; git push"
check ask "$own" "PPG_SET=1; cd \"\${PPG_SET:+$own_yes}\"; git push"
check allow "$own_yes" 'cd "$HOME/../own" && git push'
check allow "$own_yes" 'cd ~/../own && git push'

# Scripts: a shell's options before -c or before the file; a file written in pieces; a file
# run by its path, alone or behind a command that runs what follows it; a group or a
# substitution that prints the script.
check ask "$own_yes" "bash -euo pipefail -c 'git push'"
check ask "$own_yes" "printf 'git push\\n' > x.sh; bash -euo pipefail x.sh"
check ask "$own_yes" "echo 'echo start' > x.sh; echo 'git push' >> x.sh; sh x.sh"
check allow "$own_yes" "echo 'git push' > x.sh; echo 'echo start' > x.sh; sh x.sh"
check ask "$own_yes" "printf '%s\\n' 'echo start' 'git push' > x.sh; bash x.sh"
check ask "$own_yes" "echo 'git push' > x.sh; chmod +x x.sh; ./x.sh"
check ask "$own_yes" "echo 'git push' > x.sh; chmod +x x.sh; timeout 60 ./x.sh"
check ask "$own_yes" "echo 'git push' > x.sh; chmod +x x.sh; env CI=1 ./x.sh"
check ask "$own_yes" "{ echo 'echo start'; echo 'git push'; } | bash"
check ask "$own_yes" "(echo 'git push') | sh -s"
check ask "$own_yes" "bash <(echo 'git push')"
check ask "$own_yes" "push_it() { git push; }; trap push_it EXIT"
check ask "$own_yes" 'git() { command git "$@"; }; git push'
check ask "$own_yes" 'n=$(( $(git push 2>&1 | wc -l) + 1 ))'
check ask "$own_yes" "dash -c 'git push'"
check ask "$own_yes" "ksh -c 'git push'"
check ask "$own_yes" "watch -n 60 'git push'"
check ask "$own_yes" "parallel 'git push' ::: 1"
says 'through podman' "$own" "podman exec app sh -c 'git push'"
says 'through kubectl' "$own" "kubectl exec pod -- sh -c 'git push'"
check allow "$own_yes" "env --chdir=$own git push"
check allow "$own_yes" "env -C $own git push"
check ask "$own" "env --chdir=$own_yes git push"

# A push that only shows what it would send is none. The last of --dry-run and --no-dry-run
# stands, and a word that an option takes is not an option.
check allow "$own_yes" 'git push -n'
check allow "$own_yes" 'git push origin main --dry-run'
check allow "$own_yes" 'git push --help'
check ask "$own_yes" 'git push --dry-run --no-dry-run'
check allow "$own_yes" 'git push --no-dry-run --dry-run'
check ask "$own_yes" 'git push -o -n origin main'
check ask "$own_yes" 'git push --push-option --dry-run origin'

# --repo says where a push goes only when no remote is named in its own place.
check ask "$fork" 'git push --repo=upstream'
check allow "$fork" 'git push --repo=upstream origin main'
check allow "$fork" 'git push --repo upstream mine main'
check ask "$fork" 'git push upstream --repo=origin'

# A remote the command itself re-points is judged by the address it is given: the owner of the
# origin, as the repo stands when the guard runs, says nothing about it. `git remote add` of a
# name the repo has fails, unless the command took the name away first.
says 'points at another repo first' "$own" "git remote set-url origin https://github.com/someone-else/x.git; git push origin main"
check ask "$own" "git remote set-url origin https://github.com/someone-else/x.git; git push"
check allow "$own" "git remote set-url origin git@github.com:example-owner/a.git && git push"
check allow "$own" "git remote set-url origin https://github.com/another-owner/moved.git && git push -u origin main"
check ask "$own" "git remote remove origin; git remote add origin https://github.com/someone-else/x.git; git push -u origin main"
check ask "$own" "git remote rename origin old; git remote add origin https://github.com/someone-else/x.git; git push origin"
check allow "$own" "git remote add origin https://github.com/someone-else/x.git; git push origin main"
check ask "$other" "git remote add origin $own; git push origin main"
says 'cannot be followed' "$own" "git remote set-url --add origin https://github.com/someone-else/x.git; git push"
check ask "$own" "git remote set-url --push origin https://github.com/someone-else/x.git && git push origin"
check ask "$own" "git remote set-url origin \"\$URL\" && git push"
check ask "$own" "git remote add extra https://github.com/someone-else/x.git; git push extra main"
# A repo with no origin, given one under a listed owner by the command itself, counts as that
# owner's from there on.
check allow "$noorigin" "git remote add origin https://github.com/example-owner/new.git && git push -u origin main"
check allow "$noorigin" "git remote add origin git@github.com:another-owner/new.git; git push -u origin HEAD"
check ask "$noorigin" "git remote add origin https://github.com/someone-else/new.git && git push -u origin main"
check ask "$noorigin" "git remote add upstream https://github.com/example-owner/new.git && git push -u upstream main"
check allow "$own" "git remote add extra https://github.com/another-owner/x.git; git push extra main"
check ask "$tmp" "git clone -q https://github.com/example-owner/x.git && cd x && git remote set-url origin https://github.com/someone-else/y.git && git push"

# What only lists or shows remotes changes nothing; neither does a setting that has no say in
# where a push goes. One that has makes the owner of the origin say nothing.
check allow "$own" "git remote -v; git push"
check allow "$fork" "git remote -v && git push"
check allow "$fork" "git remote show origin && git push"
check allow "$own" "git config user.email dev@example.com && git push"
check allow "$own" "git config --get remote.origin.url; git push"
check allow "$own" "git -c http.version=HTTP/1.1 push"
check allow "$own" "git config push.autoSetupRemote true && git push"
check allow "$own" "git config branch.autoSetupRebase always && git push"
check allow "$own" "git config remote.origin.prune true && git push"
check allow "$own" "git -c push.default=current push"
check ask "$own" "git config branch.main.pushRemote elsewhere && git push"
check ask "$own" "git config remote.pushDefault elsewhere && git push"
check ask "$own" "git config remote.origin.url https://github.com/someone-else/x.git && git push"
check ask "$own" "git config url.git@github.com:someone-else/.pushInsteadOf https://github.com/example-owner/ && git push"
says 'settings of own that decide where a push goes' "$own" "git config remote.origin.pushurl https://github.com/someone-else/x.git; git push"
check ask "$own" "git config url.https://github.com/someone-else/.insteadOf https://github.com/example-owner/ && git push"
check ask "$own" "git config \"\$KEY\" x && git push"
says 'settings of own that decide where a push goes' "$own" "git -c remote.origin.pushurl=https://github.com/someone-else/x.git push"
check allow "$other_no" "git -c remote.origin.pushurl=https://github.com/someone-else/x.git push"
check allow "$tmp" "git init -q scratch && cd scratch && git config user.email dev@example.com && git remote add origin ../bare.git && git commit -q --allow-empty -m one && git push -q origin HEAD"

# A clone under another name for its remote has no origin to be judged by; a worktree of a
# repo the command makes belongs to that repo; `gh repo clone` takes the folder it is given.
check ask "$tmp" "git clone -q -o hub https://github.com/example-owner/x.git cl1 && cd cl1 && git push origin main"
check allow "$tmp" "git clone -q https://github.com/example-owner/x.git cl2 && git -C cl2 worktree add ../wt2 -b f && cd wt2 && git push -u origin f"
check ask "$tmp" "git clone -q https://github.com/someone-else/x.git cl3 && git -C cl3 worktree add ../wt3 -b f && cd wt3 && git push -u origin f"
check allow "$tmp" "gh repo clone example-owner/tool mine-tool && cd mine-tool && git push"
check ask "$tmp" "gh repo clone someone-else/tool theirs-tool && cd theirs-tool && git push"

# The GraphQL mutations that move a branch or mark a PR ready name no repo that can be read; a
# query that only asks about refs is none of them.
says 'inside a GraphQL call' "$own" "gh api graphql -f query='mutation { updateRef(input: {refId: \"x\", oid: \"y\"}) { clientMutationId } }'"
says 'inside a GraphQL call' "$own" "gh api graphql -f query='mutation { mergeBranch(input: {repositoryId: \"x\", base: \"main\", head: \"f\"}) { clientMutationId } }'"
says 'by its id' "$own" "gh api graphql -f query='mutation { markPullRequestReadyForReview(input: {pullRequestId: \"x\"}) { clientMutationId } }'"
says 'by its id' "$own" "gh api graphql -f query='mutation { updatePullRequestBranch(input: {pullRequestId: \"x\"}) { clientMutationId } }'"
check allow "$own_yes" "gh api graphql -f query='{ repository(owner: \"o\", name: \"r\") { refs(first: 5, refPrefix: \"refs/heads/\") { nodes { name } } } }'"

# The launcher takes nothing but an explicit ending from its program: 10, nothing to say; 11,
# its answer is written; 2, it has said why. Any other ending blocks the call.
mkdir -p "$tmp/stand"; cp "$hook" "$tmp/stand/pr-push-guard.sh"
asked=$(json 'git push' "$own_yes")
for st in 0 1 3 9 12 255; do
  printf 'exit %s;\n' "$st" >"$tmp/stand/pr-push-guard.pl"
  err=$(printf '%s' "$asked" | "$tmp/stand/pr-push-guard.sh" 2>&1 >/dev/null); code=$?
  [ "$code" -eq 2 ] && [[ $err == *"ended with status $st and no answer"* ]]; ok "a program that ends with status $st: exit 2 with a message (got $code: $err)" $?
done
: >"$tmp/stand/pr-push-guard.pl"
printf '%s' "$asked" | "$tmp/stand/pr-push-guard.sh" >/dev/null 2>&1; code=$?
[ "$code" -eq 2 ]; ok "an empty program file: exit 2 (got $code)" $?
head -c 2000 "${hook%.sh}.pl" >"$tmp/stand/pr-push-guard.pl"
printf '%s' "$asked" | "$tmp/stand/pr-push-guard.sh" >/dev/null 2>&1; code=$?
[ "$code" -eq 2 ]; ok "a program file cut short: exit 2 (got $code)" $?
printf 'exit 10;\n' >"$tmp/stand/pr-push-guard.pl"
out=$(printf '%s' "$asked" | "$tmp/stand/pr-push-guard.sh" 2>&1); code=$?
[ "$code" -eq 0 ] && [ -z "$out" ]; ok "a program that ends with 10: allowed, nothing said (got $code: $out)" $?
printf 'print "{}"; exit 11;\n' >"$tmp/stand/pr-push-guard.pl"
out=$(printf '%s' "$asked" | "$tmp/stand/pr-push-guard.sh" 2>/dev/null); code=$?
[ "$code" -eq 0 ] && [ "$out" = '{}' ]; ok "a program that ends with 11: its answer is passed on (got $code: $out)" $?
printf 'print STDERR "why\\n"; exit 2;\n' >"$tmp/stand/pr-push-guard.pl"
err=$(printf '%s' "$asked" | "$tmp/stand/pr-push-guard.sh" 2>&1 >/dev/null); code=$?
[ "$code" -eq 2 ] && [ "$err" = why ]; ok "a program that ends with 2: exit 2 with its own message (got $code: $err)" $?
# Post mode only records: a program that fails there blocks nothing and records nothing.
printf 'exit 3;\n' >"$tmp/stand/pr-push-guard.pl"
out=$(printf '%s' "$asked" | PR_PUSH_GUARD_FOREGROUND=1 PR_PUSH_GUARD_DELAY=0 "$tmp/stand/pr-push-guard.sh" post 2>&1); code=$?
[ "$code" -eq 0 ] && [ -z "$out" ]; ok "post mode with a failing program: exit 0, nothing said (got $code: $out)" $?

# Started through a link, or through a link to a link, it finds the program beside the real file.
ln -s "$hook" "$tmp/linked.sh"; ln -s linked.sh "$tmp/linked-twice.sh"
[[ $(printf '%s' "$asked" | "$tmp/linked.sh" 2>/dev/null) == *'"ask"'* ]]; ok 'started through a link: asks' $?
[[ $(printf '%s' "$asked" | "$tmp/linked-twice.sh" 2>/dev/null) == *'"ask"'* ]]; ok 'started through a link to a link, named from its own folder: asks' $?
# A shell function named perl, exported into the environment, does not stand in for perl.
got=$( (perl() { exit 0; }; export -f perl; printf '%s' "$asked" | "$hook") 2>/dev/null)
[[ $got == *'"ask"'* ]]; ok 'an exported function named perl: still asks' $?

# More shells and more ways to give a variable a value.
check ask "$own_yes" "ash -c 'git push'"
check ask "$own_yes" $'bash -s main <<\'EOF\'\ngit push origin "$1"\nEOF'
check allow "$own_yes" "typeset d=$own; cd \"\$d\"; git push"
check allow "$own_yes" "readonly d=$own; cd \"\$d\"; git push"
check ask "$own_yes" "f() { d=$own; }; cd \"\$d\" && git push"
check allow "$own_yes" "D=$own; cd \"\${D:-$own_yes}\" && git push"
check ask "$own" "D=$own_yes; cd \"\${D:-$own}\"; git push"
check ask "$own" ": \"\${D:=$own_yes}\"; cd \"\$D\" && git push"

# How the text is cut into commands: a backslash before $ in a heredoc that a shell runs; a
# line that ends in &&; a `cd` with no folder, which goes home; a function, which a shell
# started for a script of its own does not know.
check ask "$own_yes" $'bash <<EOF\necho \\$(git push)\nEOF'
check allow "$own_yes" $'cat <<EOF\n\\$(git push)\nEOF'
check ask "$own_yes" $'git status &&\ngit push'
says 'not a git repository' "$own" 'cd; git push'
says 'pushd +1' "$own" "pushd $own_yes; pushd +1; git push"
check allow "$own_yes" "f() { git push; }; bash -c 'f'"
check ask "$own_yes" "f() { git push; }; eval f"
check allow "$own_yes" 'git push -h'
says 'not there' "$tmp" "git clone -q --bare https://github.com/example-owner/x.git b.git && cd b.git && git push"

# An array written out in the command stands for its words; so do prefix{a,b}suffix and what
# an unquoted $(echo ...) prints.
check ask "$own_yes" 'args=(push -u origin feature); git "${args[@]}"'
check ask "$own_yes" 'cmd=(git push origin feature); "${cmd[@]}"'
check ask "$own_yes" 'args=(push origin); args+=(feature); git "${args[@]}"'
check ask "$own_yes" 'b=feature; args=(push origin "$b"); git "${args[@]}"'
check allow "$own_yes" 'args=(status --short); git "${args[@]}"'
check allow "$own_yes" 'args=(push origin); args=(status); git "${args[@]}"'
check ask "$own_yes" 'git {push,origin,feature}'
check allow "$own_yes" "git commit -m '{push,origin}'"
check ask "$own_yes" '$(echo git push)'
check allow "$own_yes" 'echo "$(echo git push)"'

# A variable that `unset`, `printf -v` or a function called since has changed is not read off.
check ask "$own" "d=$own; unset d; cd \"\${d:-$own_yes}\" && git push"
check ask "$own" "d=$own; printf -v d %s $own_yes; cd \"\$d\" && git push"
check ask "$own" "f() { d=$own_yes; }; d=$own; f; cd \"\$d\" && git push"
check allow "$own_yes" "f() { d=$own_yes; }; f; d=$own; cd \"\$d\" && git push"

# A `case` whose subject is a substitution: its first arm is a command of its own.
check ask "$own" "case \"\$(uname)\" in Darwin) cd $own_yes ;; *) cd $own_headno ;; esac && git push"
check allow "$own" "case \"\$(uname)\" in Darwin) cd $own_headno ;; *) cd $other_no ;; esac && git push"

# A written file is the same file however its path is spelled; a trap may be nothing but a
# function's name; a `cd` past a folder that is not there may fail.
check ask "$own_yes" "echo 'git push' > x.sh; sh ./sub/../x.sh"
check ask "$own_yes" "echo 'git push' > ./x.sh; bash x.sh"
check ask "$own_yes" "cleanup() { git push; }; trap cleanup EXIT"
check ask "$own_yes" "cd $own/nope/.. ; git push"
check allow "$own_yes" "cd $own/pkg/.. ; git push"

# A GraphQL query kept in a file is read: as the command wrote it, or as it lies on disk.
printf 'mutation($id:ID!){markPullRequestReadyForReview(input:{pullRequestId:$id}){clientMutationId}}\n' >"$tmp/ready.graphql"
printf 'query { viewer { login } }\n' >"$tmp/viewer.graphql"
says 'by its id' "$own" "gh api graphql -F query=@$tmp/ready.graphql -F id=PR_1"
check allow "$own_yes" "gh api graphql -F query=@$tmp/viewer.graphql"
says 'by its id' "$own" "printf 'mutation { updatePullRequestBranch(input: {pullRequestId: \"x\"}) { clientMutationId } }' > q.graphql; gh api graphql -F query=@q.graphql"

# What cannot be followed to its end is asked about: a pushd stack past 64 folders, and a
# command whose functions make the walk take more steps than it is given, or, on a machine too
# busy to get that far, more time.
says 'pushd more often than can be followed' "$own" "$(printf 'pushd . >/dev/null; %.0s' $(seq 70)) git push"
deep=$(for i in $(seq 1 22); do printf 'f%d() { f%d; f%d; }\n' "$i" $((i + 1)) $((i + 1)); done; printf 'f23() { git status; }\nf1; cd %s; git push' "$own_yes")
decide "$own" "$deep"
[[ $got = ask && ( $reason == *'too many, to be followed'* || $reason == *'seconds to follow'* ) ]]; ok "want an ask that says the command cannot be followed to its end, got $got ($reason)" $?

# What a name is given is not split into words: the name holds all of it, and stands for each
# word only where it is used unquoted.
check ask "$own_yes" 'X=$(echo git push); $X'
check ask "$own_yes" 'words="push origin main"; args=$words; git $args'
check allow "$own_yes" 'X=$(echo git push); echo "$X"'

# A function defined in the command that runs the words it is given ("$@", $*, "$1"): those
# words are a command. One that only prints them is none.
check ask "$own_yes" 'run() { echo "+ $*" >&2; "$@"; }; run git push'
check ask "$own_yes" $'retry() { local n=0; until "$@"; do n=$((n+1)); [ "$n" -ge 3 ] && return 1; sleep 1; done; }\nretry git push origin feature'
check ask "$own_yes" 'quiet() { "$@" >/dev/null 2>&1; }; quiet git push'
check ask "$own_yes" 'x() { command "$@"; }; x git push'
check ask "$own_yes" 'x() { eval "$*"; }; x git push'
check ask "$own_yes" 'with_timer() { local s=$SECONDS; "$@"; echo "took $((SECONDS - s))s"; }; with_timer gh pr ready 12'
check allow "$own_yes" 'log() { echo "[$(date)] $*"; }; log git push is next'

# Redirections written after a group belong to the group: its `cd` still counts. The last
# command of a pipeline may run in the shell itself (zsh), so its `cd` may count too.
check ask "$own" "{ cd $own_yes && git pull -q; } > pull.log 2>&1; git push"
check ask "$own" "{ cd $own_yes; } 2>/dev/null; git push"
check allow "$own_yes" "{ cd $own; } 2>/dev/null; git push"
check ask "$own" "true | cd $own_yes; git push"

# A script the command writes is found again under a name with a variable in it, from another
# folder, as a copy, and where it is the whole of a -c script.
check ask "$own_yes" $'cat > "$TMPDIR/deploy.sh" <<\'EOF\'\n#!/bin/bash\ngit push origin feature\nEOF\nchmod +x "$TMPDIR/deploy.sh" && "$TMPDIR/deploy.sh"'
check ask "$own_yes" 'f=$(mktemp); echo "git push" > "$f"; bash "$f"'
check ask "$own_yes" "echo 'git push' > sub/p.sh; (cd sub && sh p.sh)"
check ask "$own_yes" "cd sub; echo 'git push' > p.sh; cd ..; sh sub/p.sh"
check ask "$own_yes" "echo 'git push' > p.sh; cp p.sh q.sh; sh q.sh"
check ask "$own_yes" $'bash -c "$(cat <<\'EOF\'\ngit push\nEOF\n)"'
check ask "$own_yes" "echo 'git push' > p.sh; sh -c \"\$(cat p.sh)\""
check allow "$own_yes" "echo 'git status' > p.sh; sh -c \"\$(cat p.sh)\""

# A word broken over two lines, and what an unquoted substitution prints, are read as written out.
check ask "$own_yes" $'git pu\\\nsh origin feature'
check ask "$own_yes" 'git $(echo "push origin") feature'
check ask "$own_yes" '$(echo -n git) push'

# A setting that is only asked for changes nothing; one taken away does.
check allow "$own" "git config remote.origin.url; git push"
check allow "$own" 'url=$(git config remote.origin.url); echo "pushing to $url"; git push'
check allow "$own" "git config --show-origin remote.origin.url; git push"
check ask "$own" "git config --unset remote.pushDefault; git push"
check ask "$own" "git config set remote.pushDefault elsewhere && git push"

# `gh repo create ... --clone` makes a clone of the new repo; what follows -- in `gh repo
# clone` is for git.
check allow "$tmp" "gh repo create example-owner/newtool --private --clone && cd newtool && git commit -q --allow-empty -m init && git push -u origin main"
check ask "$tmp" "gh repo create someone-else/newtool --private --clone && cd newtool && git push -u origin main"
check allow "$tmp" "gh repo clone example-owner/tool -- --depth 1 && cd tool && git push"

# A folder that is in no repository pushes nothing: it counts only where the command can be
# in no folder that is in one.
check allow "$own" "npm ci && cd pkg && npm test; cd ..; git push"
check allow "$tmp" 'd=$(mktemp -d); git clone -q https://github.com/example-owner/tool.git "$d/tool"; cd "$d/tool"; git commit -q --allow-empty -m fix; git push; cd - >/dev/null; rm -rf "$d"'
says 'not a git repository' "$tmp" 'git push'

# A remote the command re-points counts for a push from any folder of the repo; a push address
# the repo already has for its origin is where a push goes.
check ask "$own/pkg" "git remote set-url origin https://github.com/someone-else/x.git && cd .. && git push"
check ask "$own" "(cd pkg && git remote set-url origin https://github.com/someone-else/x.git); git push"
pu=$(mk pu 'https://github.com/example-owner/a.git'); git -C "$pu" remote set-url --push origin 'https://github.com/someone-else/elsewhere.git'
check ask "$pu" 'git push'

# A GraphQL query is read wherever the command shows it; settings handed to git through the
# environment cannot be followed.
says 'by its id' "$own" $'gh api graphql -f query="$(cat <<\'EOF\'\nmutation($id: ID!) { markPullRequestReadyForReview(input: {pullRequestId: $id}) { pullRequest { number } } }\nEOF\n)" -f id=PR_1'
says 'by its id' "$own" $'gh api graphql --input - <<\'EOF\'\n{"query":"mutation{markPullRequestReadyForReview(input:{pullRequestId:\\"PR_1\\"}){pullRequest{number}}}"}\nEOF'
says 'by its id' "$own" "printf '%s' 'mutation(\$id:ID!){markPullRequestReadyForReview(input:{pullRequestId:\$id}){clientMutationId}}' > \"\$TMPDIR/ready.graphql\"; gh api graphql -F query=@\"\$TMPDIR/ready.graphql\" -f id=PR_1"
says 'by its id' "$own" $'gh api graphql -F query=@- <<\'EOF\'\nmutation { markPullRequestReadyForReview(input: {pullRequestId: "x"}) { clientMutationId } }\nEOF'
says 'GIT_CONFIG_COUNT' "$own" 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.pushurl GIT_CONFIG_VALUE_0=https://github.com/someone-else/x.git git push'
says 'config-env' "$own" 'U=https://github.com/someone-else/x.git git --config-env=remote.origin.pushurl=U push'

# A variable holding thousands of words, used a thousand times, is past what is followed.
says 'too many, to be followed' "$own" "v=\"$(printf 'a %.0s' $(seq 2048))\"; $(printf 'echo $v; %.0s' $(seq 1200)) git push"

# A line that ends in the } or ) of a group, or of a function's body, ends there: the next
# line is a command of its own, and its `cd` counts. A line that ends in && or | goes on.
check allow "$own_yes" $'f() { echo hi; }\ncd '"$own"$'\ngit push'
check ask "$own" $'(cd pkg && true)\ncd '"$own_yes"$'\ngit push'
check ask "$own" $'{ true; }\ncd '"$own_yes"$'\ngit push'
check allow "$own_yes" $'die() { echo "error: $*" >&2; exit 1; }\ncd '"$own_headno"$' || die "no checkout"\ngit pull -q --ff-only || die "pull failed"\ngit push -q'
check ask "$own_yes" $'git status &&\n\ngit push'
check ask "$own" $'true |\ncd '"$own_yes"$'\ngit push'
check allow "$own_yes" $'true |\ncat\ncd '"$own"$'\ngit push'

# A background session's scratch folder, which its shell knows as $CLAUDE_JOB_DIR, is the
# folder under the config folder named by the first eight characters of the session's id.
jobrepo="$HOME/.claude/jobs/0a1b2c3d/tmp/r"; mkdir -p "$(dirname "$jobrepo")"; git init -q "$jobrepo"; git -C "$jobrepo" remote add origin https://github.com/example-owner/a.git
withid() { perl -MJSON::PP -e 'print JSON::PP->new->encode({ session_id => "0a1b2c3d-1111-2222-3333-444455556666", tool_input => { command => $ARGV[0] }, cwd => $ARGV[1] })' "$1" "$2" | "$hook" 2>/dev/null; }
[ -z "$(withid 'cd "$CLAUDE_JOB_DIR/tmp/r" && git push' "$own_yes")" ]; ok 'a repo in the session'\''s job folder is found through $CLAUDE_JOB_DIR' $?
[[ $(json 'cd "$CLAUDE_JOB_DIR/tmp/r" && git push' "$own_yes" | "$hook" 2>/dev/null) == *'"ask"'* ]]; ok 'without a session id the folder cannot be told' $?

# A shell of its own starts anew each round of a loop: its `cd` moves nothing in the next one.
check allow "$tmp" 'for d in own another; do (cd "$d" && git fetch -q && git push -q); done'
check allow "$tmp" $'for d in own another\ndo\n  (\n    cd "$d" && git push -q\n  )\ndone'
check allow "$tmp" 'for d in own another; do out=$(cd "$d" && git push -q 2>&1); done'
check ask "$tmp" 'for d in own own_yes; do (cd "$d" && git push -q); done'
# A loop inside such a shell still begins its second round where the first one ended.
says 'not there' "$own" '( for d in pkg lib; do cd "$d"; git push; done )'

# A shell told only to check a script (-n) runs none of it. bash takes its long options with
# one dash as well: -norc is no -c.
check allow "$own_yes" $'cat > "$TMPDIR/sync.sh" <<\'EOF\'\ngit pull -q --rebase && git push -q\nEOF\nzsh -n "$TMPDIR/sync.sh" && echo "syntax ok"'
check allow "$own_yes" "printf '#!/bin/sh\\ngit push\\n' > deploy.sh; sh -n deploy.sh && chmod +x deploy.sh"
check ask "$own_yes" "printf '#!/bin/sh\\ngit push\\n' > deploy.sh; sh -n deploy.sh && ./deploy.sh"
check ask "$own_yes" "echo 'git push' > p.sh; bash -norc p.sh"

# A function that hands the words it is given on to another that runs them, runs them through
# a variable it gave one of them to, or gives them to a shell as its script.
check ask "$own_yes" $'run() { echo "+ $*" >&2; "$@"; }\nretry() {\n  local n=0\n  until run "$@"; do\n    n=$((n + 1))\n    [ "$n" -ge 3 ] && return 1\n    sleep 1\n  done\n}\nretry git push -q origin feature'
check ask "$own_yes" 'run() { echo "+ $*"; "$@"; }; step() { echo "== $1"; shift; run "$@"; }; step "push" git push'
check ask "$own_yes" 'inner() { "$@"; }; outer() { inner "$@"; }; outer git push'
check ask "$own_yes" 'run() { local cmd=$1; shift; "$cmd" "$@"; }; run git push'
check ask "$own_yes" 'apply() { local f=$1; shift; $f "$@"; }; apply git push'
check ask "$own_yes" 'r() { sh -c "$*"; }; r git push'
check ask "$own_yes" 'r() { eval "$1"; }; r "git push"'
check ask "$own_yes" 'r() { local c=("$@"); "${c[@]}"; }; r git push'
# However the words are written in the function's body.
check ask "$own_yes" 'r() { "$1" "$2"; }; r git push'
check ask "$own_yes" 'r() { "${@}"; }; r git push'
check ask "$own_yes" 'r() { $@; }; r git push'
check ask "$own_yes" 'r() { $*; }; r git push'
check ask "$own_yes" 'r() { ( "$@" ); }; r git push'
check ask "$own_yes" 'r() { out=$("$@"); }; r git push'
check ask "$own_yes" 'r() { shift; "$1" "$2"; }; r x git push'
# Inside a function "$@" stands for the words it was called with, "${@:2}" for those from the
# second on, and after a `shift` that runs for certain for what is left. A `shift` that may
# not have run leaves them all in play; `set --` puts new words in their place.
check ask "$own_yes" 'r() { "$1" "${@:2}"; }; r git push'
check ask "$own_yes" 'f() { "${@:2:2}"; }; f x git push extra'
check ask "$own_yes" 'r() { shift; "$@"; }; r x git push'
check ask "$own_yes" 'f() { shift 2; git "$@"; }; f a b push'
check ask "$own_yes" 'f() { [ "$1" = -q ] && shift; git "$@"; }; f -q push'
check ask "$own_yes" 'f() { if [ -n "$V" ]; then shift; fi; "$@"; }; f git push'
check ask "$own_yes" 'f() { (shift; :); "$@"; }; f git push'
check ask "$own_yes" 'f() { set -euo pipefail; "$@"; }; f git push'
check ask "$own_yes" 'set -- push origin feature; git "$@"'
check ask "$own_yes" 'gp() { git push "$@"; }; gp -u origin feature'
check allow "$own" 'gp() { git push "$@"; }; gp -u origin feature'
check ask "$own_yes" 'f() { git "$1"; }; f push'
check allow "$own_yes" 'f() { git "$1"; }; f status'
check allow "$own_yes" 'f() { echo "${@:2}"; }; f x git push'
says 'shell variable' "$own" 'g() { local d=$1; shift; git -C "$d" "$@"; }; g '"$own_yes"' push'
# Where the words are written in a way that is not filled in ("${@:$n}"), a function that
# runs them is still known by its body: handed on to another function, or given to a shell.
check ask "$own_yes" 'inner() { "$@"; }; outer() { inner "${@:$n}"; }; outer git push'
check ask "$own_yes" 'r() { sh -c "${*:$n}"; }; r git push'
# What a subshell shifts away is still there once it ends.
says 'own_yes auto-reviews' "$own" 'f() { (shift; :); cd "$1"; shift; "$@"; }; f '"$own_yes"' git push'
# One push is one push, whichever way the function comes by it.
says '(1 push /' "$own_yes" 'run() { echo "+ $*"; "$@"; }; run git push'
says '(1 push /' "$own_yes" 'r() { sh -c "$*"; }; r git push'
says '(1 push /' "$own_yes" 'r() { eval "$@"; }; r git push'
# A function that only prints the words, and a word that only prints where the command starts.
check allow "$own_yes" 'log() { echo "$@"; }; warn() { log "WARN: $*"; }; warn git push is next'
check allow "$own_yes" 'run() { echo "+ $*"; "$@"; }; run echo git push is next'
check allow "$own_yes" 'sudo echo git push'
# The words are read where the function runs them: a `cd` it makes first counts, and the
# folder the function was called in does not.
check ask "$own" 'at() { (cd "$1"; shift; "$@"); }'$'\n''at '"$own_yes"' git push -q'
check allow "$own_yes" 'at() { (cd "$1"; shift; "$@"); }'$'\n''at '"$own"' git push -q'
check ask "$own" 'run_in() { local d=$1; shift; (cd "$d" && "$@"); }; run_in '"$own_yes"' git push'
check allow "$own" 'run_in() { "$@"; }; run_in cd pkg; git push'
check ask "$own" 'run_in() { "$@"; }; run_in cd '"$own_yes"'; git push'

# A script written under the name a function is given, and run by that name.
check ask "$own_yes" $'mk() { cat > "$1" <<\'EOF\'\ngit push\nEOF\n}\nmk p.sh\nsh p.sh'

# The last command of a pipeline runs in the shell itself under zsh: a group or a function
# there may move it.
check ask "$own" $'echo x | { cd '"$own_yes"$'; }\ngit push'
check ask "$own" 'f() { cd '"$own_yes"'; }; echo x | f; git push'

# What stands behind || after a `cd` into a folder that is there does not run: a group and a
# function no more than a second `cd`. A push written in such a group is read all the same,
# from where the shell stood before the `cd`.
check allow "$own" 'cd pkg || { cd '"$own_yes"'; }; git push'
check allow "$own" 'go() { cd '"$own_yes"'; }; cd pkg || go; git push'
check ask "$own" 'cd nosuch || { cd '"$own_yes"'; }; git push'
check ask "$own_yes" 'cd sub || { git push; }'

# A written script under another spelling of its name: from the folder kept in $PWD, in a
# folder mktemp made, copied into a folder, installed, moved, or named through a variable that
# is spelled the same both times; and as the text a redirection hands to `bash -c`.
check ask "$own_yes" 'echo "git push" > p.sh; sh "$PWD/p.sh"'
check ask "$own_yes" 'echo "git push" > p.sh; sh "$(pwd)/p.sh"'
check ask "$own" 'd=$(mktemp -d); echo "git -C '"$own_yes"' push" > "$d/p.sh"; (cd "$d" && sh p.sh)'
check ask "$own_yes" 'echo "git push" > p.sh; mkdir -p "$TMPDIR/bin"; cp p.sh "$TMPDIR/bin/"; sh "$TMPDIR/bin/p.sh"'
check ask "$own_yes" 'echo "git push" > p.sh; install -m 755 p.sh "$TMPDIR/pp"; "$TMPDIR/pp"'
check ask "$own_yes" 'echo "git push" > a.sh; mv a.sh b.sh; sh b.sh'
check ask "$own_yes" 'echo "git push" > "$NOT_SET_HERE/p.sh"; sh "$NOT_SET_HERE/p.sh"'
check ask "$own_yes" 'echo "git push" > p.sh; bash -c "$(<p.sh)"'

# A GraphQL query is read wherever it is kept: in a file whatever its name, in a variable a
# command filled, in what is piped or redirected in.
m='mutation($id: ID!) { updatePullRequestBranch(input: {pullRequestId: $id}) { clientMutationId } }'
body='{"query":"mutation { updatePullRequestBranch(input: {pullRequestId: 1}) { clientMutationId } }"}'
printf '%s\n' "$m" >"$own/c.graphql"
says 'by its id' "$own" 'gh api graphql -F query=@c.graphql -f id=PR_1'
says 'by its id' "$own" $'QUERY=$(cat <<\'EOF\'\n'"$m"$'\nEOF\n)\ngh api graphql -f query="$QUERY" -f id=PR_1'
says 'by its id' "$own" $'read -r -d \'\' q <<\'EOF\'\n'"$m"$'\nEOF\ngh api graphql -f query="$q" -f id=PR_1'
says 'by its id' "$own" 'q=$(cat c.graphql); gh api graphql -f query="$q" -f id=PR_1'
says 'by its id' "$own" 'gh api graphql -f query="$(sed -n 1p c.graphql)" -f id=PR_1'
says 'by its id' "$own" "jq -n --arg q 'mutation { updatePullRequestBranch(input: {pullRequestId: 1}) { clientMutationId } }' '{query:\$q}' | gh api graphql --input -"
says 'by its id' "$own" "printf '%s' '$body' > q.json; gh api graphql --input q.json"
says 'by its id' "$own" "printf '%s' '$body' > q.json; gh api graphql --input=q.json"
says 'by its id' "$own" "printf '%s' '$body' > q.json; gh api graphql --input - < q.json"
says 'by its id' "$own" "gh api graphql --input - <<< '$body'"
says 'by its id' "$own" "echo '$body' | gh api graphql --input -"
rm -f "$own/c.graphql"
# A call to another address holds no query: a mutation's name in its text is only text.
check allow "$own" 'gh api repos/example-owner/a/issues/5/comments -f body="markPullRequestReadyForReview is what gh pr ready calls."'

# A line that ends in ||, | or && goes on with the next one.
check allow "$own" $'cd pkg ||\ncd '"$own_yes"$'; git push'
check allow "$own" $'cd '"$own_yes"$' |\ncat; git push'
says 'own_yes auto-reviews' "$own" $'test -d pkg && d='"$own_yes"$' &&\ncd "$d"; git push'

# A `git config` that names its file with -f still changes where a push goes.
says 'settings of own that decide where a push goes' "$own" 'git config -f .git/config remote.origin.url https://github.com/someone-else/x.git; git push'
# A remote that pushes to another address than it fetches from is judged by where it pushes.
pushes_away=$(mk pushes_away 'https://github.com/example-owner/a.git'); git -C "$pushes_away" config remote.origin.pushurl https://github.com/someone-else/p.git
check ask "$pushes_away" 'git push'

# On Windows a folder is also named C:/x or C:\x, for what the shell calls /c/x: in the
# session's folder, in what a command names, and in what git answers. All name one folder.
case $OSTYPE in msys* | cygwin*)
  w_own=$(cygpath -m "$own") w_yes=$(cygpath -m "$own_yes") w_other=$(cygpath -m "$other")
  b_own=$(cygpath -w "$own") b_yes=$(cygpath -w "$own_yes") b_other=$(cygpath -w "$other")
  for d in "$w_own" "$b_own"; do
    check allow "$d" 'git push -u origin feature'
    check allow "$other" "git -C '$d' push"
    check allow "$other" "cd '$d' && git push"
    check allow "$other" "(cd '$d/pkg' && git push)"
    check allow "$other" "git -C '$d/../own' push"
    check allow "$other" "d='$d'; git -C \"\$d\" push"
  done
  check allow "$other" "git -C $w_own push"
  check allow "$other" "git -C ${w_own,} push"
  for d in "$w_yes" "$b_yes"; do
    says 'own_yes auto-reviews' "$d" 'git push'
    says 'own_yes auto-reviews' "$own" "git -C '$d' push"
    says 'own_yes auto-reviews' "$w_own" "cd '$d' && git push"
    says 'own_yes auto-reviews' "$own" "git -C '$d/../own_yes' push"
    says 'own_yes auto-reviews' "$b_own" 'cd ..\\own_yes && git push'
    says 'own_yes auto-reviews' "$b_own" "cd '..\\own_yes\\sub' && cd .. && git push"
  done
  for d in "$w_other" "$b_other"; do
    says 'not recorded for other' "$d" 'git push'
    says 'not recorded for other' "$own" "git -C '$d' push"
  done
  says 'is not there' "$own" "git -C '$w_own-nosuch' push"
  # From a worktree, the record of the main checkout answers.
  git -C "$own_yes" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m seed
  git -C "$own_yes" worktree add -q "$tmp/w tree" -b w-side
  says 'own_yes auto-reviews' "$(cygpath -w "$tmp/w tree")" 'git push -u origin w-side'
  # The command makes the folder under one spelling and enters it under another.
  check allow "$other" "git -C '$w_own' worktree add '$(cygpath -m "$tmp")/w-new' -b n && cd '$tmp/w-new' && git push -u origin n"
  check ask "$own" "git clone -q https://github.com/someone-else/x.git '$(cygpath -w "$tmp")\\w-cl' && cd $tmp/w-cl && git push -u origin f"
  # A script written under one spelling and run under another is still read.
  check ask "$own_yes" "echo 'git push' > '$w_yes/w.sh'; sh $own_yes/w.sh"
  # A remote on a drive is a folder on this machine; one letter and a name is not a drive.
  check allow "$own" "git push '$w_other' main"
  check allow "$own" "git push '$b_other' main"
  check ask "$own" 'git push cc:/someone-else/a.git main'
  ondrive=$(mk ondrive "$w_other")
  check allow "$ondrive" 'git push'
esac

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
