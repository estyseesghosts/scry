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
