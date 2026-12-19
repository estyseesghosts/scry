# Formats

scry names one format per input and every verb reads that name the same way.
Detection is extension first, content second: a known extension wins even when
the bytes disagree, because the same bytes can be markdown or a log depending
on the name. With no known extension, the first non-whitespace byte after an
optional BOM decides: `{` is JSONL when every non-blank line starts with `{`
and there are at least two of them, JSON otherwise; `[` is JSON; `#` is
markdown. Valid UTF-8 that is at least 90 percent printable is a transcript
when role prefixes are present and text otherwise. Everything else is binary.
`--format F` forces any format by name.

Every file accepts line (`L`) and byte (`B`) addresses. The sections below
cover the format-specific ones, what each verb does with the format, and one
real command.

## Text

**Detection.** The `.txt` extension, or no known extension and printable
UTF-8 that is not JSON, JSONL, markdown or a transcript. An empty file is text.

**Outline.** The root is `L1-(N+1)` for N lines. Children are blocks of 64
whole lines addressed `L1-65`, `L65-129` and so on, with the block count as
the element count. There is no type name; the header carries size and lines.

**Slice.** Any line or byte range, including a block address.

**Find.** Matches are attributed to the 64-line block containing them, so
rollup groups by block. That is the only structure text has.

**Query.** No.

**Addresses.** `L`, and `B` through the common resolver.

```text
$ scry outline notes.txt
# notes.txt . text . 90 B . 3 lines
  L1-4 (lines, 3 elements, 89 B)
# shown 1 of 1 units . 31 B of 90 B . no units omitted
```

## Markdown

**Detection.** The `.md` or `.markdown` extension, or no known extension and
a first non-whitespace byte of `#`.

**Outline.** A heading tree with positional dotted addresses: `md:2.1` is the
first heading under the second top-level one. A heading spans its section,
through the line before the next heading of the same or a higher level.
Frontmatter keys at the very start of the file become field units, and fenced
code is never scanned for headings. The element count is the heading count.

**Slice.** `md:` addresses by number or slug, with unique-prefix matching, and
any line or byte range.

**Find.** Matches group by the heading section that contains them, or the root
for text outside every heading.

**Query.** No.

**Addresses.** `md`, `L`.

```text
$ scry outline docs/addresses.md --max-bytes 400
# docs/addresses.md . markdown . 5,440 B . 120 lines
  md:1 (heading, 5440 B)
    md:1.1 (heading, 898 B)
    md:1.2 (heading, 755 B)
    ...
# shown 7 of 7 units . 195 B of 5.3 KB . no units omitted
```

## JSON

**Detection.** The `.json` extension, or no known extension and a first
non-whitespace byte of `[`, or `{` on a file that is not JSONL.

**Outline.** The root is `$`, and each container lists its members lazily:
per-key type, byte size, element count, null count for arrays, and nesting
depth. Only visited units are built, so a huge minified document stays cheap.

**Slice.** JSON paths (`$.key`, `$["odd key"]`, `$[3]`, `$[3:5]`,
`$[*]`) and any line or byte range. An index range or wildcard resolves to the
parent container with a span over exactly the selected children.

**Find.** Matches group by the deepest container or field containing them.

**Query.** No.

**Addresses.** JSON path, `L`.

```text
$ scry outline data.json
# data.json . json . 50 B . 1 line
  $.name (string, 6 B)
  $.tags (array, 2 elements, 0 nulls, 9 B)
  $.nested (object, 1 key, 7 B)
    $.tags[0] (string, 3 B)
    $.tags[1] (string, 3 B)
    $.nested.n (number, 1 B)
# shown 6 of 6 units . 183 B of 50 B . no units omitted
```

## JSONL

**Detection.** The `.jsonl` or `.ndjson` extension, or no known extension
and at least two non-blank lines, each starting with `{`.

**Outline.** The root is `$` with kind array. Each non-blank line is one
child: a record `rec:N-N+1` when it parses as exactly one JSON value, or a
line unit labelled bad json when it does not. Bad lines are never dropped. The
element count is the non-blank line count.

**Slice.** Record ranges, JSON paths into a record (`$[N].key`), and line or
byte ranges.

**Find.** Matches group by the record or field containing them.

**Query.** Yes. It is currently the only format query accepts.

**Addresses.** `rec`, JSON path, `L`.

```text
$ scry outline session.jsonl --max-bytes 300
# session.jsonl . jsonl . 11,037,076 B . 6942 lines
  rec:0-1 (object, 116 B)
  rec:1-2 (object, 120 B)
  rec:2-3 (object, 82 B)
  ...
# shown 11 units . 287 B of 11 MB . next: scry slice session.jsonl 'rec:11-12'
```

## CSV

**Detection.** The `.csv` or `.tsv` extension. The delimiter is read from the
first non-blank line, comma or tab, counted outside quotes; comma wins ties.

**Outline.** The root is the record range `rec:0-M`. Each well-formed data row
is a record unit carrying its cell count; a row with the wrong cell count or an
unterminated quote is a line unit labelled bad row. The first row is a header
only when it parses and every later row has the same cell count. Fields are
not child units in v1.

**Slice.** Record ranges and line or byte ranges. There is no field address.

**Find.** Matches group by record, and bad rows by line.

**Query.** Not yet. CSV is a record format, but the engine rejects it with
"query supports JSONL only for now".

**Addresses.** `rec`, `L`.

```text
$ scry outline table.csv
# table.csv . csv . 26 B . 3 lines
  rec:0-1 (record, 7 B)
  rec:1-2 (record, 6 B)
# shown 2 of 2 units . 48 B of 26 B . no units omitted
```

## Log

**Detection.** The `.log` extension only. Logs are not sniffed from content.

**Outline.** The root spans every line. Each masked template is a child
addressed at its first occurrence, `L<a>-<a+1>`, labelled with the template
bounded to 80 bytes and carrying its occurrence count. Timestamps, level words
and masking rules are heuristic but deterministic and documented in
`src/formats/log.zig`: quoted strings, UUIDs, hex runs, Unix paths and digit
runs become placeholders so lines that differ only in values group together.

**Slice.** Line and byte ranges.

**Find.** Matches group by template group, which is addressed at its first
line because a group's lines are scattered.

**Query.** No.

**Addresses.** `L`.

```text
$ scry outline app.log
# app.log . log . 130 B . 3 lines
  L1-2 (lines, 1 element, 34 B)
  L2-3 (lines, 1 element, 49 B)
  L3-4 (lines, 1 element, 44 B)
# shown 3 of 3 units . 96 B of 130 B . no units omitted
```

## Transcript

**Detection.** The `.transcript` extension, or content that looks like one:
valid UTF-8 with at least two role-prefixed lines, or one role line that is
the first non-blank line. A `.txt` file with role prefixes is a transcript.
Roles are `user`, `assistant`, `human`, `ai`, `tool` and `system` at
column 0, followed immediately by `:`, optionally wrapped in `**`.

**Outline.** The root spans every line. Each turn is `turn:N`, 0-based and
half-open, carrying its role and line count and spanning from its role line to
the line before the next turn. Lines before the first role prefix form one
preamble child and consume no turn number.

**Slice.** Turn ranges and line or byte ranges.

**Find.** Matches group by turn.

**Query.** No.

**Addresses.** `turn`, `L`.

```text
$ scry outline chat.transcript
# chat.transcript . transcript . 87 B . 3 lines
  turn:0-1 (turn, 1 element, role user, 27 B)
  turn:1-2 (turn, 1 element, role assistant, 42 B)
  turn:2-3 (turn, 1 element, role user, 15 B)
# shown 3 of 3 units . 143 B of 87 B . no units omitted
```

## Code

**Detection.** An extension with a vendored tree-sitter grammar: `.zig`,
`.c`, `.h`, `.rs`, `.py`, `.ts`, `.tsx`, `.js`, `.go`. A code extension
with no grammar is an error, not a fallback. Content is never sniffed as code.

**Outline.** The root is the whole file labelled with the language. Top-level
symbols are children, and nested symbols are qualified: `sym:Parser.parse`.
A duplicated qualified name prints with `@L<line>` so every printed address
names exactly one unit. Node types without a name field fall back to the
grammar's node type, as in `sym:struct_declaration@L34`.

**Slice.** Symbol addresses, exact then unique prefix, and line or byte ranges.

**Find.** Matches group by the symbol containing them, or the root for text
outside every symbol.

**Query.** No.

**Addresses.** `sym`, `L`.

```text
$ scry outline src/Tree.zig --max-bytes 400
# src/Tree.zig . code . 40,385 B . 1148 lines
  sym:struct_declaration@L34 (struct, 42 B)
  sym:init (function, 114 B)
  sym:resolve (function, 654 B)
  ...
# shown 11 units . 399 B of 39 KB . next: scry slice src/Tree.zig 'sym:enum_declaration@L282'
```

## Binary

**Detection.** Anything that is not valid printable UTF-8: invalid UTF-8,
fewer than 90 percent printable bytes, or an explicit `--format binary`. NUL
bytes usually land here through the printable ratio.

**Outline.** The root is `B0-<len>` (`B0-1` for an empty file) with a magic
guess as its type name (`elf`, `png`, `gzip`, `sqlite`, or `binary`).
Children are 4 KiB chunks addressed as byte ranges, materialized lazily above
1024 chunks, so a huge file costs one resolver rather than one unit per chunk.
The line count in the header is the newline count and is not meaningful.

**Slice.** Byte ranges and line ranges. A byte span prints as a 16-bytes-per-
line hexdump with an ASCII gutter; `--raw` still passes the exact bytes
through, and the budget rules still apply, cutting at the budget inside a
single oversized line and naming the byte continuation.

**Find.** Matches group by 4 KiB chunk.

**Query.** No.

**Addresses.** `B`, canonical here, and `L`.

```text
$ scry slice zig-out/bin/scry B0-32
00000000  7f 45 4c 46 02 01 01 00  00 00 00 00 00 00 00 00  |.ELF............|
00000010  02 00 3e 00 01 00 00 00  a0 79 92 01 00 00 00 00  |..>......y......|
```
