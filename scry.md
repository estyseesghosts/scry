scry: implementation plan
Status: planning complete, 2026-12-19. Nothing built yet.
1. What scry is
scry is one binary that lets an agent inspect a large file without loading it into context. Four verbs share one address space and one output contract: outline shows structure within a byte budget, slice reads one unit by address, find searches and groups matches by the unit containing them, query aggregates records without printing them.
Addresses flow both ways. Every command prints addresses that every other command accepts, so an agent can always move from map to region to detail and back. Every output ends with what was omitted and the exact next command.
The harness shortcomings it targets, one contract rule each:
Shortcoming	Rule
fixed line caps, blind to structure	budgeted structural selection, never a bare line cap
cuts mid-line or mid-object	snap to the enclosing boundary; never split a line
offset drift between filtered outputs	stable addresses resolved against the file itself
silent truncation	footer always states shown, total, omitted, next
terse errors that end the loop	errors carry the deepest valid path, its siblings, and a suggested command
stderr noise, repeated probe turns	one deterministic stream; --json when piped
Non-goals for v1: repo-wide file discovery, editing, embeddings, an interactive UI, network access. One file per invocation; find across a glob comes later.
2. CLI surface
Binary scry, kebab-case flags, no sub-subcommands.
Global flags: --json, --max-bytes N, --max-tokens N, --format F, --no-cache, --cache-dir P, --color auto|never|always, --help, --version. --max-tokens is sugar at 4 bytes per token, documented as an estimate. The default budget is 8192 bytes.
scry outline FILE [--addr ADDR] [--depth N] [--max-bytes B]
scry slice   FILE ADDR [--max-bytes B] [--raw]
scry find    FILE PATTERN [--literal] [--ignore-case] [--addr A]
                          [--max-matches N] [--max-bytes B]
                          [--rollup auto|always|never] [--context N]
scry query   FILE [--count] [--unique PATH] [--range PATH] [--nulls PATH]
                  [--by PATH] [--where PATH=OPVALUE] [--top N]
FILE may be - for stdin on outline, find and query. slice spools stdin to the runtime dir first, because addresses need seeking, and says so in the footer.
3. Contracts
3.1 Addresses
One grammar, printed canonically, accepted everywhere.
Kind	Canonical	Also accepted	Applies to
line	L120-180	L120, L120+60	every file
byte	B0-4096	B0	every file; canonical for binary
JSON path	$.events[100:120]	$["odd.key"]	JSON
record	rec:100-120	rec:100	JSONL, CSV
markdown	md:2.1	md:installation	markdown
symbol	sym:Parser.parse	sym:Parser.parse@L120	code
turn	turn:45-60	turn:45	transcripts
JSON path grammar: $ for the root, then .key, ["quoted key"], [N], [N:M] (half-open), [*]. Keys containing dots or brackets use the quoted form.
Resolution: exact match, then unique prefix (symbols and markdown slugs), then an error listing the candidates. A printed canonical address is always unambiguous on that file version: a duplicate symbol prints with @L appended.
Round-trip invariant: every address printed by outline resolves with slice, and the resolved span lies inside the unit it named.
3.2 Budget
--max-bytes is the real knob: exact and testable. --max-tokens is sugar, never a promise.
1. Payload bytes never exceed the budget, unless a single atom (line or record) exceeds it; then exactly that atom is shown, truncated, with an explicit [truncated N bytes] marker.
2. A line is never split. A structural unit is never split when a smaller enclosing unit could be shown instead.
3. At least one atom is shown for a non-empty file.
4. The footer is always present and always names the first omitted address plus the command that fetches it.
5. Same file, same flags, same bytes out. No timestamps, no hash-map iteration order.
outline fills breadth-first, so shallow coverage arrives before depth. slice fills in document order from the requested start, so the continuation cursor is meaningful.
3.3 Output envelope
Text mode: meta lines prefixed with #, content undecorated so it stays copy-pastable.
# sessionlog02.json . json . 511,596 B . 1 line
$.meta (object, 3 keys, 212 B)
  model: "..." (string, 40 B)
  ...
# shown 6 of 214 units . 7.9 KB of 500 KB . next: scry slice sessionlog02.json '$.messages[0:12]'
JSON mode is one versioned object on stdout:
{
  "v": 1,
  "path": "sessionlog02.json",
  "format": "json",
  "file": { "bytes": 511596, "lines": 1 },
  "shown": { "units": 6, "bytes": 7900 },
  "units": [
    { "addr": "$.meta", "kind": "object", "label": "meta", "lines": [1, 1], "bytes": 212, "children": 3 }
  ],
  "next": { "addr": "$.messages[0:12]", "command": "scry slice sessionlog02.json '$.messages[0:12]'" },
  "truncated": true
}
Human text and JSON never mix on stdout. --raw on slice passes bytes through unescaped.
3.4 Errors and exit codes
Exit 0 success, 1 no matches (find only), 2 every error. Errors go to stderr, one line, then at most three hint lines:
scry: $.msg: no such key at $.messages[3]
hint: keys here: role (string), content (array, 12), model (string)
hint: try: scry slice f.json '$.messages[3]'
Categories: usage (unknown verb or flag, nearest valid spelling), file, format, address (malformed, not found, ambiguous), regex (PCRE2 offset plus a caret snippet), query (missing field, with the first record's schema).
4. Architecture
src/main.zig                    composition root: args, Io, allocator, exit code
src/cli.zig                     argv -> Command, help text
src/commands/outline.zig
src/commands/slice.zig
src/commands/find.zig
src/commands/query.zig
src/Address.zig                 grammar, parse, format, resolve
src/budget.zig                  selection over a unit iterator, footer stats
src/output.zig                  text and JSON envelopes
src/diagnostics.zig             error kinds and hint rendering
src/Source.zig                  mmap, stdin spool, line index, encoding quirks
src/Unit.zig                    Unit, Span, UnitKind, Children
src/Tree.zig                    arena tree, address resolver, pre-order iterator
src/format.zig                  detection and dispatch
src/formats/text.zig
src/formats/markdown.zig
src/formats/json_spans.zig
src/formats/json_tree.zig
src/formats/jsonl.zig
src/formats/log.zig
src/formats/transcript.zig
src/formats/csv.zig
src/formats/code.zig
src/TreeSitter.zig               extern wrapper: Parser, Tree, Node
src/grammars.zig                extension -> language, node-type tables
src/search/literal.zig
src/search/regex.zig            PCRE2 wrapper
src/index/sidecar.zig
src/index/unit_index.zig
Files that are types keep TitleCase; namespaces stay snake_case.
Core types:
pub const Span = struct { start: u64, end: u64, line_start: u32, line_end: u32 };

pub const UnitKind = enum {
    file, object, array, field, record, heading, symbol, turn, bucket, lines,
};

pub const Unit = struct {
    addr: Address,
    kind: UnitKind,
    label: []const u8,
    span: Span,
    meta: Meta,          // type name, element count, nulls, level, role
    children: Children,
};

pub const Children = union(enum) {
    none,
    eager: []const Unit,      // arena-owned
    lazy: LazyChildren,      // format-specific resolver: (document, span) -> iterator
};
Children.lazy is what keeps a 500 MB file cheap: the tree stores spans, and only the nodes the budget visits are ever materialized. One arena per command, freed once.
Data flow: parse argv, open source, detect format, build the root unit, walk with the budget, render. No command ever sees the format tag.
Memory bounds:
Structure	Bound
source	mmap, virtual only
line index	8 B per line; sparse (every 256 lines) above 256 MB
unit tree	arena; only visited units materialized
JSON scan state	O(depth), depth capped at 256
query maps	100k distinct values, then a notice
tree-sitter	proportional to file, freed after the command
Index sidecar: lives in $XDG_CACHE_HOME/scry/, keyed by sha256(path)[0..16] plus device, inode, mtime_ns, size, format version and scry version. The payload holds the line index, container child tables, unit spans and a string table. Writes are atomic (temp file, fsync, rename), so concurrent agents can never corrupt it. It is best effort: any failure silently falls back to scanning. Built on demand at 4 MB and above; --no-cache and --cache-dir control it.
5. Formats
Format	outline	slice	find	query
text	size, lines, longest line, block index	L/B ranges	lines	no
markdown	heading tree, frontmatter keys, fences	heading or line range	lines, grouped by heading	no
json	per-key type, bytes, length, depth	$ paths	matches attributed to deepest container	via records only
jsonl	schema per field, record count, bad lines	rec ranges	lines or records	yes
csv	columns, types, row count	rec ranges	lines	yes
log	time range, level histogram, template counts	L ranges	lines	no
transcript	turn count, roles, per-turn bytes	turn ranges	lines, grouped by turn	no
code	symbols with signatures and ranges	sym or lines	lines, grouped by symbol	no
binary	size, magic guess, printable ratio	B ranges as hexdump	bytes	no
JSON and JSONL run on a streaming span tokenizer, not tree-sitter: a tokenizer keeps O(depth) memory where a full parse tree would cost hundreds of MB on a 500 MB minified file. Container children are enumerated by resuming the scan at a span, and the sidecar caches those child tables for huge files.
JSONL schema inference merges one summary struct per field across every record: type set, presence, nulls, min/max, distinct sample. Bad records are counted and their line numbers listed, never silently dropped.
Logs and transcripts are heuristic and deterministic, documented exactly: timestamp shapes (ISO 8601, [HH:MM:SS], leading epoch), level words, digit/UUID/path masking for templates, and role prefixes (user:, assistant:, tool:) for turns.
Code goes through tree-sitter with vendored grammars (section 6). Each language has a node-type table mapping grammar nodes to symbol kinds; nested symbols get qualified addresses like sym:Parser.parse. Parse recovery is reported in the header, so an agent knows when structure is only approximate.
Encoding quirks are handled once, in Source: CRLF, BOM, NUL bytes, invalid UTF-8. Bytes in, escaped bytes out (\xNN), never a silent replacement character.
6. Build and dependencies
Zig 0.17.0 is at /home/terezi/.cache/seer/ghostty-vt/zig-x86_64-linux-0.17.0/zig. build.zig.zon pins minimum_zig_version = "0.17.0"; symlinking it into ~/.local/bin is a local convenience, not part of the repo.
- tree-sitter runtime 0.26.x: vendored through build.zig.zon, compiled as C in build.zig.
- Grammar packages (Zig, C, Rust, Python, TypeScript/TSX, JavaScript, Go): vendored the same way.
- PCRE2 10.49: linked from the system (-lpcre2-8, header present at /usr/include/pcre2.h).
- libc: required by both C libraries.
- No duckdb in v1. Parquet support can arrive later as an optional feature.
The C surface is wrapped once: TreeSitter.zig and search/regex.zig expose Zig types with slices, error unions and explicit ownership; extern declarations keep C names only at that boundary. No translate-c step, since the needed API surface is about twenty functions.
Build steps: zig build, zig build test, zig build bench.
7. Testing
Fixtures in tests/fixtures/: minified.json, pretty.json, nested.json, bad.json, lines.jsonl, mixed.jsonl, transcript.jsonl, app.log, README.md, nested.md, sample.zig/c/rs/py/ts, crlf.txt, bom.json, binary.bin, huge-line.json (one 1 MB line). Real-world corpora (the local session logs, the style guides, local source trees) are used by the bench script, never by unit tests, which must stay hermetic.
Layer	What it proves
unit tests	each module beside its code
golden tests	exact stdout per command, fixture and flag set; updated only via zig build update-goldens
property tests	budget invariants, address round-trip, determinism, slice span containment
fuzz	json_spans, markdown headings, address parser, log masker
allocation tests	FailingAllocator sweep over each command
integration	the built binary run on fixtures, exit codes and stderr
benchmarks	hyperfine plus /usr/bin/time -v on generated 100 MB files
CI is zig fmt --check src/ tests/ and zig build test.
8. Milestones
M0 - skeleton and contracts. jj git init ~/workdir/scry; build files pinned to 0.17.0; Address parser; budget selection over synthetic units; output envelopes; diagnostics; README with the six-line tool description. Acceptance: zig build test green; address round-trip and budget invariants as property tests.
M1 - source, text, markdown. mmap and stdin, line index, encoding quirks, text and markdown adapters, outline and slice. Acceptance: every printed address resolves; CRLF and BOM fixtures byte-exact; a markdown outline fits 8 KB.
M2 - JSON and JSONL. Span tokenizer, JSON path resolution, JSONL schema inference, transcript detection, first sidecar version. Acceptance: a local session log outlines within 8 KB; a 100 MB minified JSON outlines in bounded memory; $ path skipping works.
M3 - find. Literal search, PCRE2 wrapper, enclosing-unit attribution, rollup. Acceptance: counts match an rg oracle on fixtures; rollup triggers exactly when over budget; regex errors show a caret.
M4 - query. One-pass JSONL and CSV engine with where/by/count/unique/range/nulls. Acceptance: results match a jq or python oracle; memory stays bounded on 100 MB; the distinct-value cap is visible.
M5 - code via tree-sitter. Vendored runtime and grammars, wrapper, per-language tables, symbol addresses. Acceptance: outlines on real source files; nested qualified symbols; error recovery reported; binary size measured.
M6 - index, benchmarks, polish. Final sidecar format, bench suite, memory caps, docs (docs/addresses.md, docs/output.md, docs/formats.md, docs/agent.md). Acceptance: repeated slice on a 100 MB file under 20 ms; recorded bench numbers.
M7 - release readiness. Frozen --json envelope, complete help, install notes, ReleaseSafe build, smoke tests.
9. Risks
- Grammar fetching needs network access; the fallback is vendoring sources into the repo.
- Grammar ABI must match the vendored runtime version; each language gets a parse test.
- Tree-sitter's C build inside Zig 0.17's build system is the largest integration risk; it stays confined to one build function.
- Binary size grows with every grammar; measured at M5, and a -Dgrammars build option is the lever if needed.
- Scope creep: the four verbs are frozen. A fifth verb requires removing one.
10. Decisions on record
- Name scry, project at ~/workdir/scry, its own jj repo.
- Four verbs, no sub-subcommands.
- tree-sitter and PCRE2 from v1.
- All three format families (code, JSON/JSONL, markdown/docs) plus logs in v1.
- Zig 0.17.0 from the local cache path above.
- No duckdb in v1.
