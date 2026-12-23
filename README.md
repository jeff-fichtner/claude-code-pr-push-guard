# claude-code-pr-push-guard

A [Claude Code](https://docs.claude.com/en/docs/claude-code) hook that stops an agent from
buying bot reviews by accident.

On many repositories, every push to a branch with an open pull request triggers an automatic
review: GitHub Copilot, CodeRabbit and similar bots re-review the **whole PR**, not just the new
commit. An agent working through review comments one at a time, or sweeping a fix across every
open PR, has no idea each push costs a full review.

## Why it exists

In one week, agent sweeps that pushed to every open PR at once (rebases, merging the base
branch in, one push per review comment) bought about 160 full Copilot reviews and used up the
review budget. Nothing in the agent's view said a push had a price.

This hook puts the price in front of a human before the push happens, and stays silent on
repositories where pushes are free.

## What it does

The hook runs on every Bash command Claude Code is about to run. It acts on the commands that
move a pull request's branch or ask for its review; everything else passes straight through:

- `git push`, and `git subtree push` (not `git push --dry-run` or `-n`, which send nothing)
- `gh pr ready` (not `gh pr ready --undo`, which only makes a draft)
- `gh pr update-branch`, which merges the base branch into the PR's branch on GitHub's side
- the `gh api` calls that do the same: a pull's `update-branch`; when the call can write, the
  merges, git refs and contents endpoints; and the GraphQL mutations `updatePullRequestBranch`,
  `markPullRequestReadyForReview`, `createCommitOnBranch`, `mergeBranch` and `updateRef`,
  wherever the command shows the query: in a word, in what a substitution prints or is given,
  in a variable that a command or a heredoc filled, fed in on standard input, or in a file
  the command writes or that is on disk, whatever its name. Only a GraphQL call holds a
  query: in a call to any other address that can be read off, a mutation's name is only text

It reads the command the way a shell does: quotes, heredocs, comments, groups, command
substitutions, `if` and `case` branches, loops and functions. So `git` and `gh` are found
however they are called: by a path (`/usr/bin/git push`), behind options (`git -C <dir> push`,
`git --no-pager push`), behind another command (`sudo git push`, `xargs git push`,
`timeout 60 git push`), in a substitution (`out="$(git push 2>&1)"`), in a function that is
called, behind a function defined in the command that runs what it is given
(`retry() { "$@" || "$@"; }; retry git push`), through an array written out earlier
(`args=(push origin main); git "${args[@]}"`), or in a script handed to a shell: `bash -c 'git push'`, `eval`, a heredoc or a pipe
into `bash`, `bash <(...)`, a `trap`, a file the same command writes (in one piece or line by
line) and then runs. A script is read even where part of it is a variable
(`bash -c "git push origin $BRANCH"`). And text that only mentions a push is not one: a commit
message, an `echo`, a `grep` pattern, a heredoc written to a file, a function never called, a
script a shell is only told to check (`bash -n deploy.sh`).

A function runs what it is given when `"$@"`, `$*` or `"$1"` stands where a command starts in
its body, when it hands those words on to another function that does
(`step() { run "$@"; }`), when it runs them through a variable it gave one of them to
(`run() { local cmd=$1; shift; "$cmd" "$@"; }`), or when it gives them to a shell as its
script (`sh -c "$*"`, `eval "$1"`). The words are read where the function runs them, so a
`cd` the function makes first counts (`at() { (cd "$1"; shift; "$@"); }; at ../other git push`
is a push from `../other`), and inside a function `"$1"` to `"$9"` stand for the words it was
called with until a `shift` or a `set`.

A file the command writes and then runs is found again under the same name, from another
folder, by a path that starts from `$PWD`, `$(pwd)` or a folder `mktemp -d` made, as a copy
(`cp`, `mv`, `install`, also into a folder), under the name a function was given
(`mk() { cat > "$1" <<EOF ... }; mk p.sh; sh p.sh`), or as the text `$(<file)` hands on.

For each push it works out which repository is targeted, then reads that repository's answer
to one question: **does it auto-review on push?** A command holding several pushes is judged
push by push, each by its own repository.

| Recorded answer | Before the push                                                                  |
| --------------- | -------------------------------------------------------------------------------- |
| `no`            | Allowed silently.                                                                |
| `yes`           | Claude Code asks you, with the cost spelled out, and notes when the command loops over several PRs. |
| nothing         | Claude Code asks you, and tells the agent to find out and record the answer first. |
| cannot tell     | Claude Code asks you, and says what it could not read.                           |

### Which repository a command is aimed at

The repository is the one the command runs in: the session's working directory, moved by each
`cd`, `pushd` or `popd` that takes effect before it, then by `git -C <dir>`. Worktrees resolve
to their main checkout; a submodule is a repository of its own.

A `cd` takes effect where a shell lets it: not past the parentheses, the substitution, the
`&` or the `bash -c` script it sits in, and inside a function only when the function is
called. Inside a pipeline it moves nothing, except that the last command of one runs in the
shell itself under zsh, so its `cd` may count, also when it sits in a group in braces or in a
function called there. Redirections after a group in braces leave the
group what it is (`{ cd a; } 2>/dev/null`). Where a `cd` runs only under a condition, the command may be in more than
one folder; the push is then judged in each, and one that asks is enough:

- each branch of an `if`, and each arm of a `case`, starts where its test left the shell; past
  the `fi` or `esac` the command may be where any branch ended, and, without an `else`, where
  it was before;
- after `&&`, a `cd` holds for the rest of its own `&&` chain; past that the command may be in
  either folder;
- a `cd` into a folder that is there is taken to work, and what is written behind its `||`
  not to run: a second `cd`, a group in braces or a function there moves nothing
  (`cd pkg || { cd ..; }` ends in `pkg`). One into a folder that is not there
  to be seen may fail, and what stands behind `||` then counts: a second `cd` starts from
  where the first one left the shell (`cd a || cd b` ends in `a` or in `b`, not in `a/b`),
  and behind any other command (`cd a || true`) the folder before the `cd` stays in play,
  unless that command ends the shell (`cd a || exit 1`);
- the commands of a loop may run in each folder the loop's own `cd`s lead to; a subshell or a
  substitution inside the loop starts anew each round
  (`for d in api web; do (cd "$d" && git push); done` pushes from `api` and from `web`);
- a `cd` into a folder that a `git clone` or a `git worktree add` in the same command is to
  make counts only if that worked, so the folder before it stays in play; so it does for a
  `cd` that goes through a folder that is not there (`cd a/missing/..`).

`cd -` and `$OLDPWD` go back to the folder before the last `cd`, and a `popd` to where the
`pushd` before it was made. `cd -P`, `git -C` and `env -C` follow a link to the folder it
points to.

`~`, `$HOME`, `$PWD`, `$(pwd)`, `$(git rev-parse --show-toplevel)` and `--show-cdup` are read.
So is a variable given a value earlier in the same command (`REPO=/path; git -C "$REPO" push`),
a folder kept in one and gone back to (`here=$(pwd); ...; cd "$here"`), `${NAME:-word}` and
its kin, and the variable of a loop over a short list written out in the command
(`for d in api web; do git -C "$d" push; done`: each is judged). A value is read as long as
nothing leaves it in doubt: a value given under a condition or in the middle of an `&&` chain
and used after it, a `read`, an `unset`, a function that gives it a value and may or may not
have run.

A repository the command itself makes is not there to be read when the hook runs, so the hook
goes by what the command says of it: a `git clone` or `gh repo clone` is judged by the address
it is cloned from, a `git init` by the remote the command then gives it, a `git worktree add`
by the repository it is added from, and a folder made with `mkdir` by the repository around
it. That holds inside a folder `mktemp -d` makes, too.

A push to a repository on the same machine reaches no bot, and is allowed whatever is
recorded: its remote is a folder (a path, or a `file:` URL). With no remote named, the push
goes where the branch is set to push (`branch.<name>.pushRemote`, `remote.pushDefault`, the
branch's own remote, else `origin`).

A push that names a remote other than `origin`, or an address, goes to some other repository.
When this checkout has a record of its own, the record still answers. When it counts as `no`
only through its origin's [owner](#owners-whose-repos-never-auto-review), the remote's owner
has to be listed too; if it is not, the hook cannot tell. A subtree push always goes by the
repository it names.

A remote's address is the one a push to it goes to: its `pushurl` where it has one.

The same holds when the command itself changes where a push goes. A remote it gives an address
(`git remote add`, `git remote set-url`) is judged by that address from there on, from any
folder of the repository, `origin` included; `git remote add` of a name the repository already has fails and changes nothing,
unless the command removed or renamed that name first. A repository with no origin and no
record, given an origin under a listed owner, counts as that owner's. After a `git config`
that sets what decides which repository a push goes to (a remote's `url` or `pushurl`,
`remote.pushDefault`, a branch's `remote` or `pushRemote`, a `url.*.insteadOf` rewrite), or
with one given through `git -c`, a repository that counts as `no` only through its origin's
owner cannot be told. Other settings (`user.name`, `push.default`), a setting that is only
asked for (`git config remote.origin.url`), and `git remote -v` change nothing.

A `gh` command that names its repository (`-R owner/repo`, a pull request's URL, a literal
`repos/owner/repo/` path in the API call, `GH_REPO=` set in the command, also behind `env`) is
judged by that name. If the folder it
runs in is a checkout of that repository, that folder's record is the answer. Otherwise a
repository under a listed owner counts as `no`, and any other cannot be told.

The hook cannot tell, and asks, when:

- the folder is named through a shell variable it cannot read or a command substitution, as in
  a loop over whatever a pattern matches (`for d in */; do git -C "$d" push; done`);
- the folder is changed by `pushd` or `popd` with a number, or by `cd -` when the folder
  before cannot be read;
- the folder is not there and the command does not make it, or no folder the command may be
  in is inside a git repository (a folder that is in none pushes nothing, so it is left out
  where the command may also be in one that is);
- the folder depends on more conditions than it follows (more than sixteen ways to go);
- the remote is named through a shell variable, or given an address that cannot be read off
  or is set with `--add` or `--push`;
- the repository is named by `--git-dir` or `GIT_DIR`;
- the command runs somewhere else or once per folder: through `ssh`, `tmux`, `screen`, `su`,
  `docker`, `podman` or `kubectl`, by `find -execdir` or `git submodule foreach`, or with a
  `{}` placeholder for the folder;
- the command is handed to a shell whose language the hook does not read: `powershell`,
  `pwsh`, `cmd` or `wsl`, also named with `.exe` or by a Windows path;
- the command holds more than 20 pushes: a sweep too long to follow one by one;
- git is handed settings through the environment (`GIT_CONFIG_COUNT`, `--config-env`);
- the command is longer than 250,000 characters, nests commands more than 200 deep, comes to
  more than 300,000 words once its variables are written out, or takes more than eight
  seconds or 200,000 steps to follow.

It asks about some commands that turn out to push nothing, or to push where pushes are free,
because it reads what a command says, not what happens when it runs: a push behind a test
that fails (`false && git push`), a branch that enters a folder that is not there
(`if [ -d a ]; then cd a; else cd b; fi` with only `b` there), a push in a group behind the
`||` of a `cd` that works (`cd sub || { git push; }`), a heredoc that is never closed,
an unquoted variable holding several words under a shell that does not split them (zsh).

### What it does not see

The hook reads the command's text; it does not run it. These pass unseen:

- a push made by a script file that was already on disk (`bash deploy.sh`, `./release.sh`), by
  an alias, by a shell function defined elsewhere, or by another tool (`make`, `npm run`);
- a script handed to a command the hook does not know runs scripts;
- a script, or the command's own name, held whole in a variable it cannot read
  (`bash -c "$cmd"`, `$GIT push`), and a word put together from variables, from a
  substitution or from the shell's arguments (`git pu$x`, `git $(echo pu)sh`, `git "$@"`
  outside a function);
- a script the command writes and then runs under a name it cannot match with the one it was
  written under: through a variable spelled differently the two times
  (`s="$TMPDIR/p.sh"; echo ... > "$s"; bash "$TMPDIR/p.sh"`), through a link, from a folder
  entered by a variable (`cd "$TMPDIR" && sh ./p.sh`), by `find -exec sh` or `xargs sh`, or
  written by a loop; one whose text only arrives as it runs (`eval "$(cat p.sh)"`); and
  one sourced from a process substitution (`. <(echo ...)`);
- a `cd` that fails although its folder is there when the hook looks: the command removed,
  emptied or locked the folder first (`rm -rf sub; cd sub || cd other`), or gave `cd` more
  words than it takes;
- settings handed to git through `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM` or
  `GIT_CONFIG_PARAMETERS`, or through a file that a `git config include.path` brings in;
- a variable that `eval` or a sourced file changes after the command gave it a value, or one
  that changes between where a function is written and where it is called;
- a pull request named by a URL that only arrives as the command runs
  (`gh pr ready "$(gh pr view 12 -R other/repo --json url -q .url)"`);
- `GH_REPO` or `GIT_DIR` set outside the command, in the environment the session runs in.

### Where the answer is recorded

In the repository's `CLAUDE.local.md`, a file Claude Code already reads as private,
per-checkout instructions:

```markdown
Auto-review on push: no
```

`yes` or `no`, case-insensitive; markdown emphasis such as `**no**` is read too. Keep the file
out of git: add `CLAUDE.local.md` to `.git/info/exclude` or your global gitignore.

When the answer is missing, the agent is told how to find it: look at recent PR timelines for
bot review requests landing within about a minute of a push, confirm with you, then write the
line. After that the hook asks about that repository only when the answer is `yes`, or when a
command leaves it unable to tell which repository is meant.

### Owners whose repos never auto-review

If none of the repositories under some GitHub owners auto-review (personal repos without
Copilot, for example), list those owners in `PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS` so their repos count as `no`
without recording anything. Set it in both hook commands, as shown under
[Install](#install): post mode needs it as much as pre mode, because it only watches repos
that count as `no`. A shell `export` is not enough on its own, since hooks inherit Claude
Code's environment, and Claude Code started from the desktop app or an IDE may never have read
your shell profile.

Space-separated, case-insensitive, matched against the `origin` remote's owner on github.com.
Unset, no owner is presumed and every unrecorded repo asks. A record in `CLAUDE.local.md`
always wins over this list.

### Catching auto-review when it turns on

A repository that counts as `no` can start auto-reviewing later (someone enables Copilot code
review, or the owner list is wrong). In post mode, after the first push a command makes to
such a repository the hook starts a detached background check: about 30 seconds later it asks GitHub whether a
Copilot review was requested on the pushed branch's PR within two minutes of the push. If so,
it writes `Auto-review on push: yes` into `CLAUDE.local.md` (flipping an existing `no` in
place, and noting the PR and times), so the next push asks. It never flips `yes` back to `no`.

This detection recognises Copilot review requests. For other bots, record `yes` by hand.

## Install

Requirements: `bash`, `git` 2.31 or later, and `perl` 5.14 or later (it ships with macOS, with
most Linux systems and with Git for Windows). With an older git the hook cannot find a
repository's main checkout, and asks about every push. Post mode also needs the GitHub CLI
`gh`, signed in. Tested on macOS and on Windows with Git for Windows; not yet run on Linux.

1. Put `pr-push-guard.sh` and `pr-push-guard.pl` side by side somewhere stable (the first
   starts the second), and make the first executable:

   ```bash
   chmod +x pr-push-guard.sh
   ```

2. Register it in `~/.claude/settings.json` (or a project's `.claude/settings.json`) as both a
   PreToolUse and a PostToolUse hook on the Bash tool. Use the absolute path to the script:

   ```json
   {
     "hooks": {
       "PreToolUse": [
         {
           "matcher": "Bash",
           "hooks": [{ "type": "command", "command": "/path/to/pr-push-guard.sh" }]
         }
       ],
       "PostToolUse": [
         {
           "matcher": "Bash",
           "hooks": [{ "type": "command", "command": "/path/to/pr-push-guard.sh post" }]
         }
       ]
     }
   }
   ```

   With an owner list, put it in front of **both** commands:

   ```json
   "command": "PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS='your-github-user' /path/to/pr-push-guard.sh"
   "command": "PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS='your-github-user' /path/to/pr-push-guard.sh post"
   ```

3. Restart Claude Code, or open `/hooks` to check they are loaded.

On Windows, Claude Code has a PowerShell tool beside the Bash tool, and a command that tool
runs is not handed to a hook on `Bash`. The hook reads the Bash tool's language, not
PowerShell's, so the way to keep every push in front of it is to turn the PowerShell tool
off: Claude Code's documentation gives the variable `CLAUDE_CODE_USE_POWERSHELL_TOOL`, set
to `0` in the environment or in `settings.json`. Claude then runs everything through Git
Bash, PowerShell commands included (`powershell -Command`), and a push inside one of those
is asked about. A folder may be named the Windows way (`C:/x`, or `C:\x` in quotes) as well as
Git Bash's (`/c/x`).

The PreToolUse hook answers `ask` or stays silent, so you keep the final say on every push.
The exceptions are the cases where it cannot do its work at all: `perl` or `pr-push-guard.pl`
is missing; it was handed no input, input holding a NUL byte, or input that names a command
it acts on and is not the JSON a hook receives (input that holds none of those words is
passed without a look); its program fails, is cut short, or ends without saying how; or its answer
cannot be written. Then it blocks the Bash call with a message rather than let pushes through
unchecked. Nothing the environment hands to bash or perl (`SHELLOPTS`, `BASH_ENV`, `PERL5LIB`,
`PERL5OPT`, a function named `perl`) changes that. Post mode only records, and blocks nothing.

`pr-push-guard.sh` may be started through a link: it looks for `pr-push-guard.pl` beside the
file the link leads to.

## Tests

```bash
bash pr-push-guard.test.sh
```

The suite builds throwaway git repositories with different origins and `CLAUDE.local.md`
records, pipes Bash-tool commands into the hook, and checks whether it asks. Post mode runs in
the foreground against a fake `gh`, so nothing touches GitHub. It exits non-zero on any
failure, and needs nothing beyond what the hook needs.

## License

[MIT](LICENSE)
