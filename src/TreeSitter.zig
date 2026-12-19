//! Minimal Zig wrapper around the vendored tree-sitter C runtime.
//!
//! C names appear only in the `extern` declarations and the opaque handle
//! types they need. The public API is Zig-shaped: `Language` carries a grammar
//! handle, `parseString` returns an error union, and `Tree` owns the parsed
//! syntax tree.
//!
//! Ownership: `parseString` returns a `Tree` that owns the whole syntax tree.
//! Nodes obtained from it borrow the tree and stay valid only while it lives;
//! `Tree.deinit` frees them all at once.

const std = @import("std");
const Allocator = std.mem.Allocator;

// Opaque mirrors of the C typedefs in api.h. They are pointer-only handles;
// the C names stay at this boundary and never reach the public API.
const TSParser = opaque {};
const TSTree = opaque {};

/// Opaque handle to a grammar, as the generated `tree_sitter_<name>` functions
/// return it. Grammars are static tables, so the handle lives for the process.
pub const TSLanguage = opaque {};

/// A tree-sitter grammar.
pub const Language = struct {
    /// The grammar's static handle, as returned by a `tree_sitter_<name>`
    /// function.
    handle: *const TSLanguage,

    /// Wraps a grammar handle returned by a generated grammar function.
    pub fn init(handle: *const TSLanguage) Language {
        return .{ .handle = handle };
    }
};

/// One node in a syntax tree, laid out exactly like the C `TSNode`.
///
/// A node is a lightweight value: copying one is fine, but it borrows its
/// tree, so it must not outlive the `Tree` it came from.
pub const Node = extern struct {
    context: [4]u32,
    id: ?*const anyopaque,
    tree: ?*const TSTree,

    /// Returns the grammar symbol name, such as `source_file`.
    pub fn @"type"(self: Node) []const u8 {
        return std.mem.span(ts_node_type(self));
    }

    /// Returns the byte offset where the node starts in the source.
    pub fn startByte(self: Node) u64 {
        return ts_node_start_byte(self);
    }

    /// Returns the byte offset one past the node's last byte.
    pub fn endByte(self: Node) u64 {
        return ts_node_end_byte(self);
    }

    /// Returns the number of children, named and anonymous.
    pub fn childCount(self: Node) u32 {
        return ts_node_child_count(self);
    }

    /// Returns the number of named children.
    pub fn namedChildCount(self: Node) u32 {
        return ts_node_named_child_count(self);
    }

    /// Returns the named child at `index`.
    pub fn namedChild(self: Node, index: u32) Node {
        return ts_node_named_child(self, index);
    }

    /// Returns whether the node or any descendant is an error or missing node.
    ///
    /// A grammar keeps parsing after a syntax error and marks the damaged
    /// region instead, so this is how callers learn that the tree is a
    /// recovery and its structure is only approximate.
    pub fn hasError(self: Node) bool {
        return ts_node_has_error(self);
    }

    /// Returns the child stored under the grammar field `name`, or null when
    /// the node has no such field.
    ///
    /// Field names come from the grammar's `node-types.json`, such as
    /// `name` or `body`.
    pub fn childByFieldName(self: Node, name: []const u8) ?Node {
        const length = std.math.cast(u32, name.len) orelse return null;
        const found = ts_node_child_by_field_name(self, name.ptr, length);
        if (ts_node_is_null(found)) return null;
        return found;
    }
};

comptime {
    // TSNode is four context words followed by the id and tree pointers.
    std.debug.assert(@sizeOf(Node) == 4 * @sizeOf(u32) + 2 * @sizeOf(*anyopaque));
}

/// Why parsing failed.
pub const ParseError = Allocator.Error || error{
    /// The source is longer than the C API's `uint32_t` length.
    TextTooLong,
    /// The language was generated for an incompatible tree-sitter ABI.
    IncompatibleLanguage,
    /// The parser could not produce a tree.
    ParseFailed,
};

/// A parsed syntax tree. It owns every node reachable from its root.
pub const Tree = struct {
    handle: *TSTree,

    /// Frees the tree and every node in it.
    ///
    /// The tree is invalid afterwards; call this exactly once and do not use
    /// any node obtained from it again.
    pub fn deinit(self: *Tree) void {
        ts_tree_delete(self.handle);
    }

    /// Returns the root node. The node borrows `self`.
    pub fn rootNode(self: Tree) Node {
        return ts_tree_root_node(self.handle);
    }
};

/// Parses `text` as `language` and returns the syntax tree.
///
/// The returned `Tree` owns the result; free it with `Tree.deinit`. `text` is
/// only read during the call and is not retained.
///
/// `gpa` is part of the signature for allocator consistency, but the C
/// runtime allocates through its own libc allocator, so nothing is taken from
/// it today.
pub fn parseString(gpa: Allocator, language: Language, text: []const u8) ParseError!Tree {
    _ = gpa;
    if (text.len > std.math.maxInt(u32)) return error.TextTooLong;

    const parser = ts_parser_new() orelse return error.OutOfMemory;
    defer ts_parser_delete(parser);
    if (!ts_parser_set_language(parser, language.handle)) return error.IncompatibleLanguage;

    const length: u32 = @intCast(text.len);
    const handle = ts_parser_parse_string(parser, null, text.ptr, length) orelse
        return error.ParseFailed;
    return .{ .handle = handle };
}

extern fn ts_parser_new() ?*TSParser;
extern fn ts_parser_delete(parser: *TSParser) void;
extern fn ts_parser_set_language(parser: *TSParser, language: *const TSLanguage) bool;
extern fn ts_parser_parse_string(
    parser: *TSParser,
    old_tree: ?*const TSTree,
    string: [*]const u8,
    length: u32,
) ?*TSTree;
extern fn ts_tree_delete(tree: *TSTree) void;
extern fn ts_tree_root_node(tree: *const TSTree) Node;
extern fn ts_node_type(node: Node) [*:0]const u8;
extern fn ts_node_start_byte(node: Node) u32;
extern fn ts_node_end_byte(node: Node) u32;
extern fn ts_node_child_count(node: Node) u32;
extern fn ts_node_named_child_count(node: Node) u32;
extern fn ts_node_named_child(node: Node, index: u32) Node;
extern fn ts_node_has_error(node: Node) bool;
extern fn ts_node_child_by_field_name(node: Node, name: [*]const u8, length: u32) Node;
extern fn ts_node_is_null(node: Node) bool;

// The Zig grammar's generated entry point, declared here as well so this file
// stays a standalone test root. grammars.zig declares the same symbol for the
// rest of the program.
extern fn tree_sitter_zig() callconv(.c) *const TSLanguage;

test "parseString parses Zig source" {
    const source = "pub fn main() void {}\n";
    var tree = try parseString(std.testing.allocator, Language.init(tree_sitter_zig()), source);
    defer tree.deinit();

    const root = tree.rootNode();
    try std.testing.expectEqualStrings("source_file", root.type());
    try std.testing.expectEqual(@as(u32, 1), root.namedChildCount());
    const function = root.namedChild(0);
    try std.testing.expectEqualStrings("function_declaration", function.type());

    try std.testing.expect(!root.hasError());
    const name = function.childByFieldName("name") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("identifier", name.type());
    try std.testing.expect(function.childByFieldName("body") != null);
    try std.testing.expect(function.childByFieldName("no_such_field") == null);
}
