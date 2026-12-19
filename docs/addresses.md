# Addresses

Every scry command speaks one address grammar, and an address printed by one
command is accepted by every other. That is the whole point: an agent can move
from a file's map to one region to one record without ever loading the file
into its own context. There are seven kinds of address, all of them parsed by
`src/Address.zig`, and all of them ranges or paths into the file itself.

## The seven kinds

| Kind | Canonical | Also accepted | Applies to |
| --- | --- | --- | --- |
| line | `L120-180` | `L120`, `L120+60` | every file |
| byte | `B0-4096` | `B0` | every file; canonical for binary |
| JSON path | `$.events[100:120]` | `$["odd.key"]` | JSON |
| record | `rec:100-120` | `rec:100` | JSONL, CSV |
| markdown | `md:2.1` | `md:installation` | markdown |
| symbol | `sym:Parser.parse` | `sym:Parser.parse@L120` | code |
| turn | `turn:45-60` | `turn:45` | transcripts |

Every range is half-open, `[start, end)`, matching `Span` and the JSON path
`[N:M]`. `L120-180` covers lines 120 through 179. `L120` is shorthand for
`L120-121`, and `L120+60` is shorthand for `L120-180`. Line numbers are
1-based, as they are printed; byte offsets are 0-based. An empty or reversed
range is rejected at parse time, so `L120-120`, `L180-120` and `L120+0` are
all malformed addresses.

## JSON paths

A JSON path starts at `$` for the root, then any number of steps: `.key`,
`["quoted key"]`, `[N]`, `[N:M]` or `[*]`. Keys containing dots or brackets
use the quoted form. The quoted form decodes the common JSON escapes when it
matches a label; an unknown escape, including `\uXXXX`, is compared verbatim.

Paths are kept in the spelling they were parsed from. `$.a` and `$["a"]`
name the same node, but each prints as it came in; scry does not rewrite one
into the other. `[N]` selects the zero-based child at that position, `[N:M]`
selects the half-open child range, and `[*]` selects every child. An index
range or wildcard names no single unit, so it resolves to the parent container
with a span covering exactly the selected children.

## Resolution rules

An address resolves by exact match first, then by unique prefix, then fails.
Prefix matching is what makes `md:minimum` work on a heading called
"Minimum viable documentation": no heading has that exact slug, exactly one
starts with it, so it resolves. When several candidates start with the same
needle and none equals it, the address is ambiguous and the error lists the
candidates:

```text
$ scry outline ~/workdir/style-guides/markdown-style-guide.md --addr md:capital
scry: md:capital: ambiguous address
hint: candidates: md:1.3, md:1.8.6
```

A printed canonical address is always unambiguous on that file version. When a
symbol name is duplicated, the printer appends `@L` so the address picks one by
line, as in `sym:Parser.parse@L120`. Markdown numbers are positional dotted
ordinals: `md:2.1` is the first heading nested under the second top-level
heading. Record and turn ranges must be fully covered by existing children; an
overlapping set of children resolves to the union of their spans.

## Round-trip invariant

Every address printed by `outline` resolves with `slice`, and the resolved
span lies inside the unit it named. This is a property, not a hope: the test
suite checks the address parser's canonical round trip, and the tree's
iterator test resolves every unit it yields back to that unit's span.

## A real chain

Start from the map, take one address, slice it, then search for a snippet from
the result. `A` is the 11 MB session transcript at

`/home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl`

```text
$ scry outline "$A" --addr rec:2-3
# /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl . jsonl . 11,037,076 B . 6942 lines
  rec:2-3 (object, 82 B)
    $[2].type (string, 6 B)
    $[2].mode (string, 8 B)
    $[2].sessionId (string, 38 B)
# shown 4 of 4 units . 115 B of 11 MB . no units omitted
```

The same record also answers to its JSON path, in either spelling.

```text
$ scry slice "$A" rec:2-3
{"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}
$ scry slice "$A" '$[2]["sessionId"]'
"5668d26e-127b-49ab-bc53-30f332c0911b"
```

Now search for a snippet of that record. The match is attributed back to the
record it landed in, and the footer names the next address to fetch.

```text
$ scry find "$A" '"mode":"normal"' --literal --max-matches 3
rec:2-3 (1 match)
  L3: {"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}
rec:138-139 (1 match)
  L139: {"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}
rec:164-165 (1 match)
  L165: {"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}
# truncated . next: scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'L228-229'
```

The search lands back on `rec:2-3`, the record the outline started from, and
every address in the chain is accepted by the next command.

## What applies today

The grammar accepts all seven kinds, but a kind only resolves when its format
has an adapter. Text, markdown, JSON, JSONL, CSV, logs, transcripts and binary
are wired; the code adapter has not landed, so `sym:` addresses parse but a
`.zig` file is still rejected with `format not supported yet`. `query`
reads JSONL records only.
