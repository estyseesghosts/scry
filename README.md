# scry

One binary, four verbs: outline, slice, find, query.
Every command speaks one address grammar, in and out.
One contract: budgeted structural output with stable addresses and an omissions footer.
Agents move from map to region to detail and back without losing their place.

## Building

`zig build` builds the executable. The other steps run from the repo root:

`zig build check` is the static gate. It runs `zig fmt --check` over `build.zig`, `build.zig.zon` and every Zig file, then runs the style linter in `tools/xtask.zig` over the same Zig files. It writes nothing and fails on any violation.

`zig build test` runs `check` first and then every test in the project, so a change that passes it is formatted, styled and tested.

`zig build fix` rewrites files in place: `zig fmt` first, then the linter's mechanical whitespace fixes (trailing spaces, repeated blank lines, CRLF endings, the final newline). It never changes semantics.

`zig build fmt` only runs `zig fmt` in place, without the whitespace pass.

The linter also runs by hand against single files: `zig build`, then the `xtask` binary the build produces with `check FILE...` or `fix FILE...`.

## Installing

`zig build` produces a Debug binary at `zig-out/bin/scry`. For a release
build, optimize and install in one step:

```shell
$ zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

That puts `scry` in `~/.local/bin`, so add that directory to `PATH`. As of
Zig 0.17.1 on this machine the ReleaseSafe binary is 12.7 MiB (13,330,944
bytes); the grammars dominate it.

Run `zig-out/bin/scry --help` for the full surface, and `zig build test` for
the static gate plus every test.

## Documentation

`docs/` has the details: `addresses.md` for the grammar, `output.md` for the
envelope, `formats.md` for each format, `agent.md` for agent usage, and
`benchmarks.md` for the measured numbers.
