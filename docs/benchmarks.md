# Benchmarks

scry answers these transcript questions in one call (two for a record's key
schema), with addressable output, while the unix pipelines answer them in one
turn but hand back raw text. The
turn count is mostly a wash. The context cost is not: searching for `error`
costs 8 KB with scry and 3.3 MB with rg or grep, and reading record 123 costs
8 KB either way. Where the unix pipeline is cheaper in bytes or time, it is
said plainly below: the shape pipeline prints a smaller answer, grep counts
faster, rg searches faster, sed reads a capped prefix faster.

## Setup and method

Two real transcripts from this machine, used read-only:

*   A: `5668d26e-127b-49ab-bc53-30f332c0911b.jsonl`, 11,037,076 B,
    6,942 lines, JSONL.
*   B: `agent-afcfb123f5fb311ea.jsonl`, 12,025,776 B, 5,003 lines, longest
    line 96 KB, JSONL.

The machine is a 32-core x86-64 Linux box with 58 GB of RAM. The binary is
`zig build -Doptimize=ReleaseFast` from Zig 0.17.1. The page cache was warm.
Times are hyperfine 2.0.0, `--warmup 1 --runs 5`, median ± standard
deviation; "calls" counts commands, and a shell pipeline is one turn made of
several commands. `XDG_CACHE_HOME` pointed into a scratch directory. No
sidecar cache files were created during the runs, so no cache benefit is
claimed. All figures come from commands that ran; the reproduction section
lists them.

Since the first draft of this document, `slice` and `find` truncate an
oversized atom at the budget and print `# truncated N bytes of M . next:
scry slice FILE 'B<a>-<b>'` instead of emitting the whole line. Every number
below was measured with that binary.

## File shape

Question: what is this file, how big is it, and what keys do records have?

| answer | calls | stdout | wall | addresses |
| --- | --- | --- | --- | --- |
| scry | 2 | 8,777 B | 41.6 ms | yes |
| unix pipeline | 1 turn, 4 commands | 3,589 B | 92.9 ms | no |

The scry numbers are `outline A` (8,467 B, 21.9 ± 1.6 ms) plus
`outline A --addr rec:0-1` (310 B, 19.7 ± 1.2 ms) to show one record's keys.
The unix pipeline is `wc -lc`, the first record's `jq keys`, the union key
histogram over the whole file, and a 400-byte tail.

What the agent gets immediately: file size and line count, a record map with
a stable address and byte size for every record, and a footer naming the next
address. What it still has to do: there is no union key schema in one
outline, so it must ask record by record. The unix pipeline answers the
union question in one go and costs 2.5x fewer bytes, but it takes 2.2x the
wall time of both scry calls and prints no addresses. On B the same pair is
23.3 ms and 8,573 B for scry against 117.1 ms and 2,227 B for the pipeline.

## Count

Question: how many records have `type == "user"`?

| answer | calls | stdout | wall | addresses |
| --- | --- | --- | --- | --- |
| `scry query A --where type=user --count` | 1 | 47 B | 9.9 ± 0.5 ms | n/a |
| `jq select(.type=="user") \| wc -l` | 1 | 4 B | 62.5 ± 1.3 ms | no |
| `grep -c '"type":"user"'` | 1 | 4 B | 0.3 ± 0.1 ms | no |

Every answer agrees: 408 on A, 753 on B. scry's 47 B is the number plus a
header line (`# records 6942 . matched 408 . bad 0`), which tells the agent
the match rate without a second call. grep is thirty times faster and prints
four bytes, but it is matching a substring, not a field; it happens to agree
on this corpus. jq is slower than scry and prints only the number.

## Distinct values

Question: which record types exist and how many of each?

| answer | calls | stdout | wall | addresses |
| --- | --- | --- | --- | --- |
| `scry query A --unique type` | 1 | 481 B | 9.5 ± 0.6 ms | no |
| `scry query A --by type --top 5` | 1 | 149 B | 9.8 ± 0.7 ms | no |
| `jq .type \| sort \| uniq -c \| sort -rn` | 1 turn, 3 commands | 213 B | 63.4 ± 1.9 ms | no |

Both say 25 distinct types and agree on every count, including the top five.
scry prints the full histogram (481 B) and can be told to print only the top
five (149 B), which is under jq's 213 B. jq remains the cheapest way to get
the complete sorted histogram in one shot if you want raw counts only. None
of these outputs carries an address, because an aggregate names values, not
places.

## Search

Question: find every line mentioning `error`.

| answer | calls | stdout | wall | addresses |
| --- | --- | --- | --- | --- |
| `scry find A error --literal --rollup never` | 1 | 8,354 B | 12.9 ± 0.8 ms | yes |
| `scry find A ... --json` | 1 | 504 B | 12.4 ± 0.3 ms | yes |
| `rg -n error A` | 1 | 3,335,197 B | 2.3 ± 0.8 ms | line numbers |
| `grep -n error A` | 1 | 3,335,197 B | 0.2 ± 0.3 ms | line numbers |

The answers agree. Run without a byte limit, scry reports 987 match
occurrences, and the lines they land on are exactly the 388 lines rg
reports; the first match line is 24 in both. scry counts occurrences, rg and
grep count lines.

What the agent gets immediately: the containing field address
(`$[23].attachment.content`), the line number, and a next command for the
byte range. rg gives line numbers and raw text, and the agent still has to
open the file. The default scry run now stops at the budget: 8,354 B, one
match plus
`# truncated 57597 bytes of 65758 . next: scry slice <file> 'B59973-117570'`.
The `--json` envelope is 504 B with the same next address. rg and grep hand
back 3.3 MB. On B the same pair is 13.2 ms and 8,397 B for scry against
2.5 ms and 3,647,205 B for rg.

Two steps into the same question, the gap stays large: rg then `sed -n
'124p' A | head -c 8192` is 3,343,389 B across 2 calls; `scry find` then
`scry slice` is 16,712 B across 2 calls, roughly 200x fewer bytes for the
same two turns.

## Reading one record

Question: show record 123.

| answer | calls | stdout | wall | addresses |
| --- | --- | --- | --- | --- |
| `scry slice A rec:123` | 1 | 8,358 B | 19.6 ± 0.8 ms | yes |
| `sed -n 124p A \| head -c 8192` | 1 | 8,192 B | 0.7 ± 0.2 ms | no |

Both now print about 8 KB: sed cuts blindly at 8,192 bytes mid-string, scry
cuts at the budget and says `# truncated 101004 bytes of 109196 . next: scry
slice <file> 'B862642-963646'`, so the rest is one addressed call away. The
first 8,192 bytes are byte-identical (`cmp -n 8192`). sed is twenty-eight
times faster and needs no follow-up if a peek is all you wanted; scry is for
when the record must be parseable and the remainder must stay reachable.

## Round trip on real data

Start from the outline, take an address it printed, slice it, then search for a
snippet from the result:

```text
$ scry outline A --addr rec:2-3
  rec:2-3 (object, 82 B)
    $[2].type (string, 6 B)
    $[2].mode (string, 8 B)
    $[2].sessionId (string, 38 B)
# shown 4 of 4 units . 115 B of 11 MB . no units omitted

$ scry slice A rec:2-3
{"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}

$ scry find A '"mode":"normal"' --literal --max-matches 3
rec:2-3 (1 match)
  L3: {"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}
rec:138-139 (1 match)
  L139: {"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}
rec:164-165 (1 match)
  L165: {"type":"mode","mode":"normal","sessionId":"5668d26e-127b-49ab-bc53-30f332c0911b"}
# truncated . next: scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'L228-229'
```

The search lands back on `rec:2-3`, the record the outline started from.
Every address in the chain is accepted by the next command.

## Debug build

The same three commands on a default `zig build` (Debug) binary, means of
five runs: outline 184.0 ms, query count 156.2 ms, find 68.2 ms. Against the
release numbers (21.9, 9.9, 12.9 ms) that is roughly 8x, 16x and 5x. Release
matters.

## Before and after the 2026-12 performance pass

Four fixes landed in one tree: PCRE2 now runs JIT-compiled, JSON string
scanning goes a word at a time, a query aggregate extracts in one traversal
instead of one per clause, and the log adapter allocates per template instead
of per line.

Measured on corpus A (the 11 MB transcript, read-only) on the same 32-core
x86-64 Linux machine, the new binary a ReleaseSafe build, every command with
`--no-cache`. Each figure is the minimum of seven runs after one warmup; RSS
is the peak of a single run.

| scenario | before min ms | after min ms | delta | RSS before → after (MiB) |
| --- | --- | --- | --- | --- |
| regex-find | 11.4 | 10.7 | -6% | 15.9 → 15.9 |
| literal-find | 7.2 | 7.6 | +6% | 13.6 → 13.1 |
| json-query | 7.8 | 6.5 | -17% | 13.1 → 12.9 |
| query-aggregate | 11.5 | 10.6 | -8% | 13.1 → 13.2 |
| log-outline | 147.7 | 135.5 | -8% | 61.1 → 31.4 |
| regex-scan | 14.1 | 8.8 | -38% | 13.8 → 13.9 |

The regex fixes move the most: `regex-scan` drops 38% on a full-file scan,
while the capped `regex-find` gains only 6% because it stops at 100 matches;
`json-query` drops 17% from the fused string scan and `query-aggregate` 8%
from the single traversal. `log-outline` gains 8% in time and halves its peak
RSS, 61.1 to 31.4 MiB, from the per-template log allocation, and
`literal-find`, which no fix targets, lands within noise at +6% on a 7 ms
minimum.

## What did not hold

The union key schema gap is real: one `scry outline` does not tell you every
key in the file, and the jq pipeline does. grep is still thirty times faster
than scry at counting, rg is five times faster at searching, and sed is far
faster at reading a capped prefix; scry's advantage there is bytes and
addressability, not speed. scry's peak RSS is 13-15 MiB against 4 MiB for
jq, grep and sed, though below rg's 16-17 MiB. The byte bound is soft in one
sense: truncation keeps the output near budget, but a truncated atom means a
second call to see the rest, and the marker gives the address for it. No
sidecar cache engaged during these runs.

## Reproduction

```shell
$ ZIG=/home/terezi/workdir/.tools/zig-x86_64-linux-0.17.1/zig
$ $ZIG build -Doptimize=ReleaseFast
$ export XDG_CACHE_HOME=$HOME/scratch/scrybench/xdg
$ A=/home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl
$ hyperfine -S --warmup 1 --runs 5 \
    "./zig-out/bin/scry outline $A" \
    "./zig-out/bin/scry outline $A --addr rec:0-1" \
    "wc -lc $A; head -1 $A | jq -r 'keys[]'; jq -r 'keys[]' $A | sort | uniq -c; tail -1 $A | head -c 400"
$ hyperfine -S --warmup 1 --runs 5 \
    "./zig-out/bin/scry query $A --where type=user --count" \
    "jq -r 'select(.type==\"user\") | 1' $A | wc -l" \
    "grep -c '\"type\":\"user\"' $A"
$ hyperfine -S --warmup 1 --runs 5 \
    "./zig-out/bin/scry query $A --unique type" \
    "jq -r '.type // empty' $A | sort | uniq -c | sort -rn"
$ hyperfine -S --warmup 1 --runs 5 \
    "./zig-out/bin/scry find $A error --literal --rollup never --max-matches 1000" \
    "rg -n error $A" "grep -n error $A"
$ hyperfine -S --warmup 1 --runs 5 \
    "./zig-out/bin/scry slice $A rec:123" \
    "sed -n '124p' $A | head -c 8192"
```
