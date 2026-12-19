# Using scry from an agent

scry exists so an agent can inspect a large file without pulling it into
context. Use it as a loop: map the file, pick a region, read the detail, and
let every printed address guide the next call. The whole interface is four
verbs over one address space, so the output of one step is always a valid
input to the next.

## The map, region, detail loop

Start with `outline`. It gives the shape within a budget, breadth-first, so
shallow coverage arrives before depth.

```text
$ scry outline "$A" | head -n 4
# /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl . jsonl . 11,037,076 B . 6942 lines
  rec:0-1 (object, 116 B)
  rec:1-2 (object, 120 B)
  rec:2-3 (object, 82 B)
```

Take one address and narrow with `--addr`. The footer's `next:` line is the
continuation when you want more of the same level.

```text
$ scry outline "$A" --addr rec:2-3 | tail -n 5
  rec:2-3 (object, 82 B)
    $[2].type (string, 6 B)
    $[2].mode (string, 8 B)
    $[2].sessionId (string, 38 B)
# shown 4 of 4 units . 115 B of 11 MB . no units omitted
```

Read the region with `slice`. It prints exactly the addressed span, escaped
for display, and stops at the budget instead of dumping the whole record.

```text
$ scry slice "$A" rec:2-3
{"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}
```

Then jump back out with `find`, which attributes each match to the unit
containing it, or with a JSON path from the outline.

## When one scry call replaces a pipeline

Four questions are worth one call instead of a shell pipeline.

Shape: `scry outline FILE` answers "what is this, how big, what is the
structure" with addresses, in about 8 KB. A `wc -lc` plus `jq keys` pipeline
answers less and prints no addresses.

Counts and aggregates: `scry query A --where type=user --count` prints the
count plus the match rate in one 47-byte answer.

```text
$ scry query "$A" --where type=user --count
# records 6942 . matched 408 . bad 0
count 408
```

Search with attribution: `scry find A error --literal` gives the containing
field address and a next command, where `rg` gives line numbers and raw text.
In the benchmark corpus scry's search output is 8 KB against 3.3 MB for rg or
grep. When you only need counts, `--json` shrinks it further:

```text
$ scry find "$A" error --json --max-matches 2
{"v":1,"path":"/home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl","format":"jsonl","file":{"bytes":11037076,"lines":6942},"shown":{"units":1,"bytes":112},"units":[{"addr":"$[23].attachment.content","kind":"string","label":"content","lines":[24,25],"bytes":30314,"children":1}],"next":{"addr":"B59973-117570","command":"scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'B59973-117570'"},"truncated":true}
```

One record: `scry slice A rec:123` prints the record within budget and, if it
cuts, the byte range that continues it. `sed -n 124p | head -c 8192` is faster
but cuts blindly mid-string and leaves the rest unreachable.

## When the unix tool is still the right pick

Speed is not scry's advantage. In the benchmarks, grep counts about thirty
times faster, rg searches about five times faster, and sed reads a capped
prefix far faster. Reach for them when raw throughput is the only goal and you
do not need the output addressable.

The union schema is the other gap: one `scry outline` does not list every key
in the file, record by record. A `jq` key histogram answers that in one shot
and in fewer bytes, though with no addresses. Use the pipeline when the
question is "what keys exist anywhere", and scry when the question is "where
is this key and what is around it".

## stdin and exit codes

`FILE` may be `-` for stdin on `outline`, `find`, `query` and `slice`.
Piping works for all four; addresses are resolved against the buffered input.

```text
$ cat "$A" | scry outline - --max-bytes 120 | tail -n 1
# shown 4 units . 103 B of 11 MB . next: scry slice - 'rec:4-5'
```

Exit codes are part of the interface. Zero is success, one is `find` with no
matches, two is every error. Branch on them instead of parsing text: a clean
find that matched nothing exits 1, and its empty output is not a failure to
retry.

## Budgets

`--max-bytes` is exact and is the flag to tune. `--max-tokens` is an estimate
at four bytes per token, useful only when a harness counts tokens, and
`--max-bytes` wins when both are present. The default is 8,192 bytes. Lower it
when you want a cheap map, raise it when a region matters:

```text
$ scry outline "$A" --max-tokens 30 | tail -n 1
# shown 4 units . 103 B of 11 MB . next: scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'rec:4-5'
```

## Machine parsing

`--json` prints one versioned object on stdout, never mixed with text, with a
fixed field order. `outline`, `slice` and `find` share the unit envelope
(`v`, `path`, `format`, `file`, `shown`, `units`, optional `content`, `next`,
`truncated`); `query` has its own summary object. Parse `next.addr` and feed
it back to `slice` to continue, and read `truncated` rather than guessing from
the byte count. Diagnostics stay on stderr as one line plus hints, so a JSON
consumer can rely on stdout being one object and nothing else.
