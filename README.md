#### d

d is for organization of source files. It organizes things like this `~/src/github.com/[owner]/[repo]` and allows easy navigation and cloning in this format.

```
➜  d                                                                                                             
usage:
  d <command> [options]
commands:
  cd <target>      navigate
  clone <target>   clone repo
  open pr          open pr on github
  tclone [-name <name>]  create a temp working clone (optional name for branch/dir)
  tclone list        list all temp working dirs (paths)
  create [-a] -m <message>   create a stacked branch and commit all changes
  squash           squash current branch commits into one and restack children
  submit           push current branch, open its pr, and register the stack
  sync             fetch + fast-forward trunk; on a stack branch also restacks the stack
  continue         resume a sync restack after resolving conflicts
  abort            abort a sync restack in progress
options:
  -v      verbose output
```

#### submit

`d submit` pushes the current branch, then registers the stack on GitHub.
GitHub only renders stacked pull requests when the PR numbers have been sent
to the repository's `/stacks` endpoint, so a push alone leaves the PRs looking
unrelated even though `gh stack view` reads the local state correctly.

Git output is flushed before any network call, so the push result appears
immediately and the API round trips happen afterwards. Per invocation that is
one request to list open PRs, one to open a PR for the current branch if it
does not have one, and one to create or extend the stack once a second PR
exists. New pull requests are opened as drafts.

Branches lower in the stack are neither pushed nor opened, so submit bottom-up.
Submitting out of order stops with an explanation rather than GitHub's opaque
"Validation Failed":

```
error: base branch 'feat-models' does not exist on origin yet
       d submit only pushes the current branch; submit 'feat-models' first
```

Pull request numbers are written back to `.git/gh-stack`, the same file the
`gh stack` extension reads, so `gh stack view --json` reports them too. Fields
d has no authority over (`id`, `merged`) are merged rather than overwritten.
Those recorded numbers are not used to skip the API lookup: only open pull
requests are queried, so a closed one correctly reads as absent and gets
reopened rather than silently relinked.

Authentication reuses the `gh` CLI. `GH_TOKEN` or `GITHUB_TOKEN` is used when
set, otherwise `d` shells out to `gh auth token` (required on macOS, where the
token lives in the keyring rather than in `hosts.yml`).

#### install

Only works for zsh for now because that's what I use. Requires HOME env variable.

```
./scripts/install.sh

source ~/.zshrc <- reload shell
```

#### contribute

This project targets Zig 0.16.0, the stable toolchain specified in
`build.zig.zon`. Install it from the [official Zig downloads](https://ziglang.org/download/),
then verify it with:

```sh
zig version
zig build test
zig build fmt
zig build --release=[small/fast]
```

Build debug with per-git-command and total command timings (stderr):
```
zig build
```

Each `git` subprocess and the overall `d <command>` invocation print `[timing]` lines.

Use `zig build run -- <args>` to run from source. The default build is Debug;
`--release=small` produces the compact binary used for installation.
