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
options:
  -v      verbose output
```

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
zig build --release=small
```

Use `zig build run -- <args>` to run from source. The default build is Debug;
`--release=small` produces the compact binary used for installation.
