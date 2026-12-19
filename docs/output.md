# Output

scry has one output contract with two renderings: a human text stream and a
versioned JSON object. Text mode prefixes meta lines with `#` and leaves
content undecorated so it stays copy-pastable. JSON mode writes one compact
object followed by a newline, with every field in a fixed order, so the same
input and flags always produce the same bytes. Human text and JSON never mix
on stdout, and nothing carries a timestamp or a hash-map ordering.

## The text envelope

`outline` prints a header, one summary line per kept unit, then a footer.

```text
# /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl . jsonl . 11,037,076 B . 6942 lines
  rec:2-3 (object, 82 B)
    $[2].type (string, 6 B)
    $[2].mode (string, 8 B)
    $[2].sessionId (string, 38 B)
# shown 4 of 4 units . 115 B of 11 MB . no units omitted
```

The header carries the path as given, the detected format, the exact file size
with thousands separators, and the line count. Each unit line is indented two
spaces per nesting level and starts with its canonical address, followed by
the facts scry has: the type name (or unit kind), an element count with its
noun (`keys` for objects, `elements` otherwise), a null count, a role, and the
span length in bytes. The label is not printed in text mode; the address is
the canonical name. The footer prints the shown and total unit counts, a
rounded human size for both the shown bytes and the file, and either the next
command or `. no units omitted`. When units were omitted the total is unknown,
because an omitted subtree is never visited, so the footer says
`# shown 275 units` rather than inventing a total.

The plan's illustrative `model: "..."` value preview is not printed. `Unit`
carries facts, not values: a field has a label and a type, but no value text,
so the text line shows what actually exists.

`slice` has no header or footer by default. It prints the escaped payload,
with no newline added after it, and only when the payload was cut, one marker
line:

```text
# truncated 203 bytes . next: scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'L2-4'
```

A cut inside a single atom also names the atom's total:

```text
# truncated 30264 bytes of 30314 . next: scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'B51982-82246'
```

`find` is intentionally greppable rather than enveloped. Ungrouped matches
print `ADDR L<line>: <text>`; the rollup form prints `ADDR (n matches)`
followed by one snippet line. Its footer appears only when something was
omitted, because a clean find is meant to stay pipeable as-is.

`query` prints its own deterministic summary: one meta line, then each
requested aggregate in a fixed order.

```text
# records 6942 . matched 408 . bad 0
count 408
```

## The JSON envelope

`--json` prints one object with the fields in this order: `v`, `path`,
`format`, `file`, `shown`, `units`, `content` (only when present), `next`,
`truncated`.

```json
{"v":1,"path":"/home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl","format":"jsonl","file":{"bytes":11037076,"lines":6942},"shown":{"units":1,"bytes":83},"units":[{"addr":"L3-4","kind":"lines","label":"","lines":[3,4],"bytes":83,"children":null}],"content":"{\"type\":\"mode\",\"mode\":\"normal\",\"sessionId\":\"5668d26e-127b-49ab-bc53-30f332c0911b\"}\x0a","next":null,"truncated":false}
```

`v` is the envelope version, currently `1`. `file` carries the whole file's
byte and line counts, and `shown` carries the kept unit count and the bytes
they cover. Each unit is `{addr, kind, label, lines, bytes, children}`, where
`lines` is the half-open `[start, end]` pair, `bytes` is the span length, and
`children` is the element count or `null`. `kind` is the format's own type
name when it supplies one, and falls back to the `UnitKind` tag otherwise.
`content` is the exact slice payload, escaped for display unless `--raw`, and
is absent for commands that print a summary instead of bytes. `next` is
`{"addr", "command"}` or `null`, and `truncated` says whether anything was
omitted.

`find --json` is always grouped, one envelope unit per attributed unit with
the match count in `children`, because the envelope has no place for
per-match snippet text. `query --json` is a separate object with its own
fixed fields (`v`, `path`, `format`, `records`, `bad_records`, `matched`,
`count`, `unique`, `range`, `nulls`, `groups`, `overflowed`), not the unit
envelope.

## The budget

The default budget is 8,192 bytes. `--max-bytes` is the real knob: exact and
testable. `--max-tokens` is sugar at four bytes per token, documented as an
estimate, and `--max-bytes` wins when both are given.

The cost of a unit depends on what the command prints. `outline` charges the
exact printed size of a summary line, so the budget bounds its actual output
and a huge container does not eat the budget for its subtree. `slice` charges
span bytes, because it prints payload bytes.

Five rules hold as implemented. First, payload bytes never exceed the budget,
unless a single atom exceeds it: `slice` then cuts at exactly the budget and
prints the explicit marker, and `outline` shows the first unit anyway and adds
a note on stderr naming the slice command for the truncated remainder. Second,
a line is never split, and `outline` never splits a unit when a smaller
enclosing unit could be shown instead. Third, at least one atom is shown for a
non-empty file. Fourth, the footer names the first omitted address and the
command that fetches it. Fifth, the same file and flags produce the same
bytes.

`outline` fills breadth-first, so shallow coverage arrives before depth.
`slice` fills in document order from the requested start, so the continuation
cursor is meaningful.

A five-byte budget still shows one unit:

```text
$ scry outline "$A" --max-bytes 5
# /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl . jsonl . 11,037,076 B . 6942 lines
  rec:0-1 (object, 116 B)
# shown 1 unit . 26 B of 11 MB . next: scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'rec:1-2'
note: rec:0-1 is 116 B, over the 5 B budget; shown anyway, slice it truncated with: scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'rec:0-1'
```

## Truncation and continuation

Every truncation is addressable. `next` is the first omitted unit and the
exact command that fetches it, never a vague "increase the limit". For
`slice`, the remainder is a line range in the general case, a byte range when
the original address was a byte range, and a byte range when the cut landed
inside one atom, so the continuation round-trips without reprinting what was
shown. For `find`, a footer inside a cut match line carries the omitted and
total byte counts.

## Exit codes

Zero is success, including a find that matched. One is `find` alone: the
search ran cleanly and matched nothing. Two is every error, from every verb.

```text
$ scry find "$A" zzzznomatch ; echo "exit=$?"
exit=1
$ scry slice "$A" 'X1' ; echo "exit=$?"
scry: X1: malformed address
hint: addresses: L1-20, B0-64, $.key, md:1.2, rec:1, turn:1, sym:name
exit=2
```

## Diagnostics

Errors go to stderr as one message line and at most three hint lines. A regex
compile failure carries the PCRE2 offset and a caret snippet:

```text
$ scry find "$A" 'a(b[c'
scry: invalid regex at offset 5: missing terminating ] for character class
hint: a(b[c
hint:      ^
```

An address that fails to resolve reports the deepest address that did resolve,
its children when they are cheap to list, and the command to try next:

```text
$ scry slice "$A" '$[2].nope'
scry: $[2].nope: no such address at rec:2-3
hint: try: scry slice /home/terezi/.claude/projects/-home-terezi-workdir/5668d26e-127b-49ab-bc53-30f332c0911b.jsonl 'rec:2-3'
```

## Raw bytes and escaping

Bytes in, escaped bytes out. `slice` passes valid UTF-8 through unchanged and
escapes every ASCII control byte and every byte of an invalid sequence as
`\xNN`, never a silent replacement character. A multi-line payload therefore
prints its line breaks as `\x0a`:

```text
$ printf 'one\ntwo\nthree\n' | scry slice - L2
two\x0a
```

`--raw` is the exact-bytes escape hatch: no escaping, no truncation, no
footer. With `--json` the raw payload lands in the `content` field instead.
