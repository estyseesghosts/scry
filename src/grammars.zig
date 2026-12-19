//! Grammar lookup: maps a source extension to the tree-sitter language that
//! parses it, and a grammar's node types to scry's symbol kinds.
//!
//! The `tree_sitter_*` accessors return each grammar's static language table,
//! so the handles are good for the life of the process. The symbol tables are
//! transcribed from each vendored grammar's `src/node-types.json`, cited on
//! every entry: a node type counts as a symbol only when that file lists it as
//! a named node of the grammar.

const std = @import("std");

const tree_sitter = @import("TreeSitter.zig");

/// The languages scry can outline.
pub const Language = enum { zig, c, rust, python, typescript, tsx, javascript, go };

// The generated entry points, one per vendored grammar. TypeScript ships two
// grammars in one repository: `tree_sitter_typescript` for `.ts` and
// `tree_sitter_tsx` for `.tsx`.
extern fn tree_sitter_zig() callconv(.c) *const tree_sitter.TSLanguage;
extern fn tree_sitter_c() callconv(.c) *const tree_sitter.TSLanguage;
extern fn tree_sitter_rust() callconv(.c) *const tree_sitter.TSLanguage;
extern fn tree_sitter_python() callconv(.c) *const tree_sitter.TSLanguage;
extern fn tree_sitter_typescript() callconv(.c) *const tree_sitter.TSLanguage;
extern fn tree_sitter_tsx() callconv(.c) *const tree_sitter.TSLanguage;
extern fn tree_sitter_javascript() callconv(.c) *const tree_sitter.TSLanguage;
extern fn tree_sitter_go() callconv(.c) *const tree_sitter.TSLanguage;

/// Returns the tree-sitter grammar that parses `language`.
pub fn handleFor(language: Language) tree_sitter.Language {
    return tree_sitter.Language.init(switch (language) {
        .zig => tree_sitter_zig(),
        .c => tree_sitter_c(),
        .rust => tree_sitter_rust(),
        .python => tree_sitter_python(),
        .typescript => tree_sitter_typescript(),
        .tsx => tree_sitter_tsx(),
        .javascript => tree_sitter_javascript(),
        .go => tree_sitter_go(),
    });
}

/// Returns the language that parses `extension`, or null when there is none.
///
/// `extension` is matched case-insensitively and may include the leading dot,
/// as `std.fs.path.extension` returns it. `.h` is C: headers are C family
/// source and the C grammar parses them. Rust answers to both `.rs`, the real
/// convention that `format.zig` detects, and `.rust`.
pub fn languageForExtension(extension: []const u8) ?Language {
    const name = if (extension.len > 0 and extension[0] == '.') extension[1..] else extension;
    if (std.ascii.eqlIgnoreCase(name, "zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(name, "c")) return .c;
    if (std.ascii.eqlIgnoreCase(name, "h")) return .c;
    if (std.ascii.eqlIgnoreCase(name, "rust")) return .rust;
    if (std.ascii.eqlIgnoreCase(name, "rs")) return .rust;
    if (std.ascii.eqlIgnoreCase(name, "py")) return .python;
    if (std.ascii.eqlIgnoreCase(name, "ts")) return .typescript;
    if (std.ascii.eqlIgnoreCase(name, "tsx")) return .tsx;
    if (std.ascii.eqlIgnoreCase(name, "js")) return .javascript;
    if (std.ascii.eqlIgnoreCase(name, "go")) return .go;
    return null;
}

/// One symbol-producing node type: the grammar node and the symbol kind it
/// maps to.
pub const SymbolRule = struct {
    /// Node type as the grammar spells it, such as `function_declaration`.
    node_type: []const u8,
    /// Symbol kind recorded in `Meta.type_name`, such as "function".
    kind: []const u8,
};

// Zig: deps/tree-sitter-zig/src/node-types.json.
const zig_rules = [_]SymbolRule{
    // "function_declaration" (fields: body, name, type).
    .{ .node_type = "function_declaration", .kind = "function" },
    // "struct_declaration" (no fields).
    .{ .node_type = "struct_declaration", .kind = "struct" },
    // "enum_declaration" (no fields).
    .{ .node_type = "enum_declaration", .kind = "enum" },
    // "test_declaration" (no fields).
    .{ .node_type = "test_declaration", .kind = "test" },
};

// C: deps/tree-sitter-c/src/node-types.json.
const c_rules = [_]SymbolRule{
    // "function_definition" (fields: body, declarator, type).
    .{ .node_type = "function_definition", .kind = "function" },
    // "struct_specifier" (fields: body, name).
    .{ .node_type = "struct_specifier", .kind = "struct" },
    // "enum_specifier" (fields: body, name, underlying_type).
    .{ .node_type = "enum_specifier", .kind = "enum" },
};

// Rust: deps/tree-sitter-rust/src/node-types.json.
const rust_rules = [_]SymbolRule{
    // "function_item" (fields: body, name, parameters, return_type,
    // type_parameters).
    .{ .node_type = "function_item", .kind = "function" },
    // "struct_item" (fields: body, name, type_parameters).
    .{ .node_type = "struct_item", .kind = "struct" },
    // "enum_item" (fields: body, name, type_parameters).
    .{ .node_type = "enum_item", .kind = "enum" },
    // "impl_item" (fields: body, trait, type, type_parameters).
    .{ .node_type = "impl_item", .kind = "impl" },
    // "trait_item" (fields: body, bounds, name, type_parameters).
    .{ .node_type = "trait_item", .kind = "trait" },
    // "mod_item" (fields: body, name).
    .{ .node_type = "mod_item", .kind = "module" },
};

// Python: deps/tree-sitter-python/src/node-types.json.
const python_rules = [_]SymbolRule{
    // "function_definition" (fields: body, name, parameters, return_type,
    // type_parameters).
    .{ .node_type = "function_definition", .kind = "function" },
    // "class_definition" (fields: body, name, superclasses, type_parameters).
    .{ .node_type = "class_definition", .kind = "class" },
};

// TypeScript: deps/tree-sitter-typescript/typescript/src/node-types.json.
const typescript_rules = [_]SymbolRule{
    // "function_declaration" (fields: body, name, parameters, return_type,
    // type_parameters).
    .{ .node_type = "function_declaration", .kind = "function" },
    // "class_declaration" (fields: body, decorator, name, type_parameters).
    .{ .node_type = "class_declaration", .kind = "class" },
    // "interface_declaration" (fields: body, name, type_parameters).
    .{ .node_type = "interface_declaration", .kind = "interface" },
    // "method_definition" (fields: body, name, parameters, return_type,
    // type_parameters).
    .{ .node_type = "method_definition", .kind = "method" },
};

// TSX: deps/tree-sitter-typescript/tsx/src/node-types.json. It lists the same
// four node types with the same fields as TypeScript, so the table is shared.
const tsx_rules = typescript_rules;

// JavaScript: deps/tree-sitter-javascript/src/node-types.json.
const javascript_rules = [_]SymbolRule{
    // "function_declaration" (fields: body, name, parameters).
    .{ .node_type = "function_declaration", .kind = "function" },
    // "class_declaration" (fields: body, decorator, name).
    .{ .node_type = "class_declaration", .kind = "class" },
    // "method_definition" (fields: body, decorator, name, parameters).
    .{ .node_type = "method_definition", .kind = "method" },
};

// Go: deps/tree-sitter-go/src/node-types.json.
const go_rules = [_]SymbolRule{
    // "function_declaration" (fields: body, name, parameters, result,
    // type_parameters).
    .{ .node_type = "function_declaration", .kind = "function" },
    // "method_declaration" (fields: body, name, parameters, receiver, result).
    .{ .node_type = "method_declaration", .kind = "method" },
    // "type_declaration" (no fields).
    .{ .node_type = "type_declaration", .kind = "type" },
};

/// Returns the symbol table for `language`.
pub fn symbolRules(language: Language) []const SymbolRule {
    return switch (language) {
        .zig => &zig_rules,
        .c => &c_rules,
        .rust => &rust_rules,
        .python => &python_rules,
        .typescript => &typescript_rules,
        .tsx => &tsx_rules,
        .javascript => &javascript_rules,
        .go => &go_rules,
    };
}

/// Returns the symbol kind for `node_type` in `language`, or null when the
/// node type is not a symbol.
pub fn symbolKind(language: Language, node_type: []const u8) ?[]const u8 {
    for (symbolRules(language)) |rule| {
        if (std.mem.eql(u8, rule.node_type, node_type)) return rule.kind;
    }
    return null;
}

test "languageForExtension maps every supported extension" {
    const cases = [_]struct { extension: []const u8, language: Language }{
        .{ .extension = ".zig", .language = .zig },
        .{ .extension = ".c", .language = .c },
        .{ .extension = ".h", .language = .c },
        .{ .extension = ".rust", .language = .rust },
        .{ .extension = ".rs", .language = .rust },
        .{ .extension = ".RS", .language = .rust },
        .{ .extension = ".py", .language = .python },
        .{ .extension = ".ts", .language = .typescript },
        .{ .extension = ".tsx", .language = .tsx },
        .{ .extension = ".js", .language = .javascript },
        .{ .extension = ".go", .language = .go },
        .{ .extension = ".ZIG", .language = .zig },
        .{ .extension = "Py", .language = .python },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.language, languageForExtension(case.extension).?);
    }
    try std.testing.expect(languageForExtension(".json") == null);
    try std.testing.expect(languageForExtension("") == null);
}

test "every language has a non-empty symbol table" {
    for (std.enums.values(Language)) |language| {
        try std.testing.expect(symbolRules(language).len > 0);
        try std.testing.expect(symbolKind(language, "source_file") == null);
    }
}
