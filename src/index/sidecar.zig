//! Best-effort on-disk sidecar for per-file derived data.
//!
//! The sidecar is a cache, never a source of truth: every entry is keyed by
//! the file's identity (device, inode, mtime, size and a hash of its path)
//! and by the format and program versions, so a stale entry simply misses
//! and the caller falls back to scanning the file. This module stores and
//! validates opaque payload bytes; the encoding of the line index, child
//! tables, unit spans and string table belongs to the callers.
//!
//! Entries live in one directory, by default `$XDG_CACHE_HOME/scry`, as
//! `<16 hex digits of sha256(path)[0..16]>.scry`. Writes go to a unique
//! temporary file in the same directory, are fsynced, then renamed over the
//! target, so a reader never sees a partial entry and two agents writing the
//! same entry just let the last rename win.
//!
//! On-disk layout, all integers little-endian:
//!
//! | offset | size | field |
//! | --- | --- | --- |
//! | 0 | 4 | magic, the ASCII bytes "SCRY" |
//! | 4 | 4 | format version, u32 |
//! | 8 | 2 | length of the scry version string, u16 |
//! | 10 | 8 | path hash, first 8 bytes of sha256(absolute path) |
//! | 18 | 8 | device, u64 |
//! | 26 | 8 | inode, u64 |
//! | 34 | 16 | mtime in nanoseconds, i128 two's complement |
//! | 50 | 8 | file size, u64 |
//! | 58 | 4 | format version again, from the key, u32 |
//! | 62 | 8 | payload length, u64 |
//! | 70 | N | scry version string |
//! | 70+N | P | opaque payload |
//!
//! Every failure in `lookup` and `store` is swallowed: a missing directory,
//! a corrupt entry, a read-only cache or a full disk all mean "no cache",
//! never a failed command.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = std.mem.Allocator;

/// Version of the on-disk layout. Bump it whenever the header or the payload
/// encoding changes incompatibly; every older entry then misses.
pub const format_version: u32 = 1;

/// Version of the scry binary, stored in every entry.
///
/// `main.zig` has no exported version constant yet, so this mirrors its
/// private `version` literal. It must track the binary: an entry written by
/// another scry version misses rather than being trusted.
pub const scry_version = "0.0.0";

/// The four magic bytes at offset 0.
const magic = "SCRY";

/// Fixed part of the header, before the scry version string.
const fixed_header_len = 70;

/// Length of an entry file name: 16 hex digits plus ".scry".
const file_name_len = 21;

/// Length of a temporary file name: the entry name, ".tmp-" and 16 hex digits.
const temp_name_len = file_name_len + 5 + 16;

comptime {
    // The documented layout: 4 + 4 + 2 + key (8 + 8 + 8 + 16 + 8 + 4) + 8.
    assert(fixed_header_len == 70);
}

/// Identity of one version of one file. An entry is valid only for an equal
/// key and an equal format version.
pub const Key = struct {
    /// First 8 bytes of sha256 of the absolute path.
    path_hash: [8]u8,
    device: u64,
    inode: u64,
    /// Modification time in nanoseconds since the Unix epoch.
    mtime_ns: i128,
    size: u64,
    /// Format version the entry was written for, duplicated in the header.
    format_version: u32,
};

/// The file identity fields taken from a platform stat.
pub const StatInfo = struct {
    device: u64,
    inode: u64,
    mtime_ns: i128,
    size: u64,

    /// Builds from a 0.17 file stat and a device id.
    ///
    /// `std.Io.File.Stat` carries no device, so the caller supplies it: on
    /// Linux, `std.posix.fstat(file.handle).dev`.
    pub fn fromFileStat(stat: std.Io.File.Stat, device: u64) StatInfo {
        return .{
            .device = device,
            .inode = @intCast(stat.inode),
            .mtime_ns = stat.mtime.nanoseconds,
            .size = stat.size,
        };
    }
};

/// Settings for one `Sidecar`.
pub const Options = struct {
    /// `--cache-dir`. Borrowed, and must outlive the sidecar and every call
    /// that resolves the cache directory.
    cache_dir: ?[]const u8 = null,
    /// `--no-cache`: `lookup` and `store` become no-ops.
    no_cache: bool = false,
    /// Files smaller than this are not cached. `store` checks `key.size`
    /// against it and is a no-op below it, so callers need not check.
    min_size: u64 = 4 * 1024 * 1024,
    /// Environment used to resolve `XDG_CACHE_HOME` and `HOME`.
    ///
    /// Zig 0.17 has no ambient environment, so the caller passes the process
    /// map (from `std.process.Init`). When it is null, only an explicit
    /// `cache_dir` can be resolved.
    environ: ?*const std.process.Environ.Map = null,
};

/// Errors from resolving the cache directory.
pub const CacheDirError = Allocator.Error || error{CacheDirUnavailable};

/// Returns the cache directory, which the caller owns and frees with `gpa`.
///
/// Resolution order: `options.cache_dir` (`--cache-dir`), then
/// `$XDG_CACHE_HOME/scry`, then `$HOME/.cache/scry`. An empty variable counts
/// as unset, as POSIX defines it. Returns `error.CacheDirUnavailable` when
/// none of the three is available.
pub fn cacheDir(gpa: Allocator, options: Options) CacheDirError![]const u8 {
    if (options.cache_dir) |given| return gpa.dupe(u8, given);
    if (options.environ) |environ| {
        if (environ.get("XDG_CACHE_HOME")) |base| {
            if (base.len != 0) return std.fs.path.join(gpa, &.{ base, "scry" });
        }
        if (environ.get("HOME")) |home| {
            if (home.len != 0) return std.fs.path.join(gpa, &.{ home, ".cache", "scry" });
        }
    }
    return error.CacheDirUnavailable;
}

/// Errors from `makeKey`.
pub const KeyError = std.process.CurrentPathAllocError;

/// Builds the cache key for `path`.
///
/// The path is resolved against the current working directory first, so
/// `a.json`, `./a.json` and an absolute spelling of the same file share one
/// hash. `stat_info` supplies the file identity and `version` is stored in
/// the key.
pub fn makeKey(
    gpa: Allocator,
    io: std.Io,
    path: []const u8,
    stat_info: StatInfo,
    version: u32,
) KeyError!Key {
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const absolute = try std.fs.path.resolveAlloc(gpa, &.{ cwd, path });
    defer gpa.free(absolute);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(absolute, &digest, .{});
    return .{
        .path_hash = digest[0..8].*,
        .device = stat_info.device,
        .inode = stat_info.inode,
        .mtime_ns = stat_info.mtime_ns,
        .size = stat_info.size,
        .format_version = version,
    };
}

/// The parsed header of one entry, without the version string or payload.
pub const Header = struct {
    magic: [4]u8,
    format_version: u32,
    scry_version_len: u16,
    key: Key,
    payload_len: u64,
};

/// One cache hit. The header is a copy; the payload is owned.
pub const Entry = struct {
    header: Header,
    /// Owned by this entry, allocated with the sidecar's allocator. Valid
    /// until `deinit`.
    payload: []const u8,

    /// Frees the payload with the allocator the sidecar was given. The entry
    /// is invalid afterwards; not safe to call twice.
    pub fn deinit(self: Entry, gpa: Allocator) void {
        gpa.free(self.payload);
    }
};

/// A handle to the cache directory. It holds no resources of its own; entries
/// are owned by their `Entry` values.
pub const Sidecar = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,

    /// Creates a sidecar. `options.cache_dir` is borrowed and must outlive the
    /// result.
    pub fn init(gpa: Allocator, io: std.Io, options: Options) Sidecar {
        return .{ .gpa = gpa, .io = io, .options = options };
    }

    /// Releases the sidecar. It owns nothing, so this is a no-op, but it pairs
    /// with `init` by convention and may be called exactly once.
    pub fn deinit(self: Sidecar) void {
        _ = self;
    }

    /// Returns the cached entry for `key`, or null on any miss or failure.
    ///
    /// A miss covers a missing directory or file, a bad magic, a format or
    /// scry version mismatch, a key mismatch and any I/O error. The caller
    /// owns the returned entry and frees it with `Entry.deinit`.
    pub fn lookup(self: Sidecar, key: Key) ?Entry {
        if (self.options.no_cache) return null;
        const dir_path = cacheDir(self.gpa, self.options) catch return null;
        defer self.gpa.free(dir_path);
        return self.lookupIn(dir_path, key) catch null;
    }

    /// Stores `payload` under `key`, best effort.
    ///
    /// Does nothing when `no_cache` is set or `key.size` is below
    /// `min_size`. Any failure, from allocation to a read-only cache, is
    /// swallowed: the caller keeps working by scanning.
    ///
    /// Two agents may store the same key at once. Each renames a complete
    /// file over the target, so a reader sees one whole entry or the other,
    /// and the last rename wins.
    pub fn store(self: Sidecar, key: Key, payload: []const u8) void {
        if (self.options.no_cache) return;
        if (key.size < self.options.min_size) return;
        const dir_path = cacheDir(self.gpa, self.options) catch return;
        defer self.gpa.free(dir_path);
        // Best effort: a failed store only means the next run scans again.
        self.storeIn(dir_path, key, payload) catch {};
    }

    /// Reads and validates one entry. I/O and decode failures are misses;
    /// only allocation failure reaches the caller.
    fn lookupIn(self: Sidecar, dir_path: []const u8, key: Key) Allocator.Error!?Entry {
        var dir = std.Io.Dir.cwd().openDir(self.io, dir_path, .{}) catch return null;
        defer dir.close(self.io);

        var name_buffer: [file_name_len]u8 = undefined;
        const name = fileName(&name_buffer, key);
        const file = dir.openFile(self.io, name, .{}) catch return null;
        defer file.close(self.io);

        const stat = file.stat(self.io) catch return null;
        const total = std.math.cast(usize, stat.size) orelse return null;
        if (total < fixed_header_len) return null;

        var read_buffer: [4096]u8 = undefined;
        var file_reader = file.reader(self.io, &read_buffer);
        const reader = &file_reader.interface;

        var fixed: [fixed_header_len]u8 = undefined;
        reader.readSliceAll(&fixed) catch return null;
        const header = decodeHeader(&fixed);

        if (!mem.eql(u8, &header.magic, magic)) return null;
        if (header.format_version != format_version) return null;
        if (header.key.format_version != format_version) return null;
        if (!keyEquals(header.key, key)) return null;
        if (header.scry_version_len != scry_version.len) return null;

        var version_buffer: [scry_version.len]u8 = undefined;
        reader.readSliceAll(&version_buffer) catch return null;
        if (!mem.eql(u8, &version_buffer, scry_version)) return null;

        const remaining = total - fixed_header_len - scry_version.len;
        const payload_len = std.math.cast(usize, header.payload_len) orelse return null;
        if (payload_len != remaining) return null;

        const payload = reader.readAllocAll(self.gpa, payload_len) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return .{ .header = header, .payload = payload };
    }

    /// Writes one entry atomically: unique temp file, fsync, rename.
    fn storeIn(self: Sidecar, dir_path: []const u8, key: Key, payload: []const u8) !void {
        try std.Io.Dir.cwd().createDirPath(self.io, dir_path);
        var dir = try std.Io.Dir.cwd().openDir(self.io, dir_path, .{});
        defer dir.close(self.io);

        var name_buffer: [file_name_len]u8 = undefined;
        const name = fileName(&name_buffer, key);
        var temp_buffer: [temp_name_len]u8 = undefined;
        const temp_name = self.tempName(&temp_buffer, name);

        // If the rename never happens, remove the temp file. A failure here is
        // best effort too: it only leaves a stray file in the cache.
        var renamed = false;
        defer {
            if (!renamed) dir.deleteFile(self.io, temp_name) catch {};
        }

        {
            const file = try dir.createFile(self.io, temp_name, .{ .exclusive = true });
            defer file.close(self.io);

            const header: Header = .{
                .magic = magic.*,
                .format_version = format_version,
                .scry_version_len = @intCast(scry_version.len),
                .key = key,
                .payload_len = @intCast(payload.len),
            };
            var header_buffer: [fixed_header_len]u8 = undefined;
            encodeHeader(header, &header_buffer);
            try file.writeStreamingAll(self.io, &header_buffer);
            try file.writeStreamingAll(self.io, scry_version);
            try file.writeStreamingAll(self.io, payload);
            try file.sync(self.io);
        }

        try dir.rename(temp_name, dir, name, self.io);
        renamed = true;
        // The directory itself is not synced: the 0.17 Io API exposes no
        // directory sync, and syncing the directory handle as a file trips
        // on descriptors the platform opened in a non-syncable mode. The
        // entry is fsynced before the rename, which is the part we control.
    }

    /// Fills `buffer` with the entry name for `key` and returns it.
    fn fileName(buffer: *[file_name_len]u8, key: Key) []const u8 {
        hexEncode(&key.path_hash, buffer[0..16]);
        @memcpy(buffer[16..], ".scry");
        return buffer;
    }

    /// Fills `buffer` with a unique temporary name derived from `name`.
    fn tempName(self: Sidecar, buffer: *[temp_name_len]u8, name: []const u8) []const u8 {
        @memcpy(buffer[0..file_name_len], name);
        @memcpy(buffer[file_name_len..][0..5], ".tmp-");
        var random_bytes: [8]u8 = undefined;
        self.io.random(&random_bytes);
        hexEncode(&random_bytes, buffer[file_name_len + 5 ..]);
        return buffer;
    }
};

/// Writes `bytes` as lowercase hex into `out`.
fn hexEncode(bytes: []const u8, out: []u8) void {
    assert(out.len == bytes.len * 2);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        out[2 * i] = digits[byte >> 4];
        out[2 * i + 1] = digits[byte & 0xf];
    }
}

/// Returns whether two keys name the same file version.
fn keyEquals(a: Key, b: Key) bool {
    return mem.eql(u8, &a.path_hash, &b.path_hash) and
        a.device == b.device and
        a.inode == b.inode and
        a.mtime_ns == b.mtime_ns and
        a.size == b.size and
        a.format_version == b.format_version;
}

/// Serializes `header` into `out`, in the documented little-endian layout.
fn encodeHeader(header: Header, out: *[fixed_header_len]u8) void {
    var offset: usize = 0;
    out[0..4].* = header.magic;
    offset = 4;
    writeField(u32, out, &offset, header.format_version);
    writeField(u16, out, &offset, header.scry_version_len);
    out[offset..][0..8].* = header.key.path_hash;
    offset += 8;
    writeField(u64, out, &offset, header.key.device);
    writeField(u64, out, &offset, header.key.inode);
    writeField(u128, out, &offset, @bitCast(header.key.mtime_ns));
    writeField(u64, out, &offset, header.key.size);
    writeField(u32, out, &offset, header.key.format_version);
    writeField(u64, out, &offset, header.payload_len);
    assert(offset == fixed_header_len);
}

/// Parses the fixed part of a header. The caller validates magic and versions.
fn decodeHeader(bytes: *const [fixed_header_len]u8) Header {
    var offset: usize = 0;
    const header_magic = bytes[0..4].*;
    offset = 4;
    const version = readField(u32, bytes, &offset);
    const version_len = readField(u16, bytes, &offset);
    const path_hash = bytes[offset..][0..8].*;
    offset += 8;
    const device = readField(u64, bytes, &offset);
    const inode = readField(u64, bytes, &offset);
    const mtime_ns: i128 = @bitCast(readField(u128, bytes, &offset));
    const size = readField(u64, bytes, &offset);
    const key_version = readField(u32, bytes, &offset);
    const payload_len = readField(u64, bytes, &offset);
    assert(offset == fixed_header_len);
    return .{
        .magic = header_magic,
        .format_version = version,
        .scry_version_len = version_len,
        .key = .{
            .path_hash = path_hash,
            .device = device,
            .inode = inode,
            .mtime_ns = mtime_ns,
            .size = size,
            .format_version = key_version,
        },
        .payload_len = payload_len,
    };
}

fn readField(comptime T: type, bytes: []const u8, offset: *usize) T {
    const n = @sizeOf(T);
    const value = mem.readInt(T, bytes[offset.*..][0..n], .little);
    offset.* += n;
    return value;
}

fn writeField(comptime T: type, bytes: []u8, offset: *usize, value: T) void {
    const n = @sizeOf(T);
    mem.writeInt(T, bytes[offset.*..][0..n], value, .little);
    offset.* += n;
}

// Tests ---------------------------------------------------------------------

const testing = std.testing;

fn testKey(path_hash: [8]u8, size: u64) Key {
    return .{
        .path_hash = path_hash,
        .device = 2049,
        .inode = 123_456,
        .mtime_ns = 1_700_000_000_000_000_000,
        .size = size,
        .format_version = format_version,
    };
}

fn expectMiss(gpa: Allocator, sidecar: Sidecar, key: Key) !void {
    if (sidecar.lookup(key)) |entry| {
        entry.deinit(gpa);
        return error.TestUnexpectedEntry;
    }
}

fn entryPathExists(tmp: *std.testing.TmpDir, io: std.Io, name: []const u8) bool {
    const file = tmp.dir.openFile(io, name, .{}) catch return false;
    file.close(io);
    return true;
}

/// The cache directory holding `tmp`'s files, as a path relative to the test
/// working directory. `tmp.sub_path` alone is relative to the testing temp
/// root, not to the working directory the sidecar resolves paths against.
fn testCacheDir(gpa: Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

test "store then lookup returns the payload" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);
    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 0 });
    defer sidecar.deinit();

    const key = testKey(.{ 1, 2, 3, 4, 5, 6, 7, 8 }, 4096);
    sidecar.store(key, "opaque payload bytes");

    const entry = sidecar.lookup(key) orelse return error.TestExpectedEntry;
    defer entry.deinit(gpa);
    try testing.expectEqualSlices(u8, "opaque payload bytes", entry.payload);
    try testing.expectEqual(format_version, entry.header.format_version);
    try testing.expectEqual(@as(u16, scry_version.len), entry.header.scry_version_len);
}

test "a changed mtime or size misses" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);
    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 0 });
    defer sidecar.deinit();

    const key = testKey(.{ 9, 9, 9, 9, 9, 9, 9, 9 }, 100);
    sidecar.store(key, "payload");

    var changed = key;
    changed.mtime_ns += 1;
    try expectMiss(gpa, sidecar, changed);
    changed = key;
    changed.size += 1;
    try expectMiss(gpa, sidecar, changed);
    changed = key;
    changed.inode += 1;
    try expectMiss(gpa, sidecar, changed);
}

test "a corrupt file misses" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);
    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 0 });
    defer sidecar.deinit();

    const key = testKey(.{ 4, 4, 4, 4, 4, 4, 4, 4 }, 64);
    sidecar.store(key, "payload");
    var name_buffer: [file_name_len]u8 = undefined;
    const name = Sidecar.fileName(&name_buffer, key);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "not a scry entry" });
    try expectMiss(gpa, sidecar, key);
}

test "a wrong magic or version misses" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);
    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 0 });
    defer sidecar.deinit();

    const key = testKey(.{ 7, 7, 7, 7, 7, 7, 7, 7 }, 64);
    var name_buffer: [file_name_len]u8 = undefined;
    const name = Sidecar.fileName(&name_buffer, key);

    var header: Header = .{
        .magic = magic.*,
        .format_version = format_version,
        .scry_version_len = @intCast(scry_version.len),
        .key = key,
        .payload_len = 3,
    };
    var header_buffer: [fixed_header_len]u8 = undefined;

    header.magic = "XCRY".*;
    encodeHeader(header, &header_buffer);
    const wrong_magic = try mem.concat(gpa, u8, &.{ &header_buffer, scry_version, "abc" });
    defer gpa.free(wrong_magic);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = wrong_magic });
    try expectMiss(gpa, sidecar, key);

    header.magic = magic.*;
    header.format_version = format_version + 1;
    encodeHeader(header, &header_buffer);
    const wrong_version = try mem.concat(gpa, u8, &.{ &header_buffer, scry_version, "abc" });
    defer gpa.free(wrong_version);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = wrong_version });
    try expectMiss(gpa, sidecar, key);
}

test "no_cache disables both lookup and store" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);

    const key = testKey(.{ 2, 2, 2, 2, 2, 2, 2, 2 }, 128);
    var enabled = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 0 });
    defer enabled.deinit();
    enabled.store(key, "payload");

    var disabled = Sidecar.init(gpa, io, .{
        .cache_dir = cache_dir,
        .min_size = 0,
        .no_cache = true,
    });
    defer disabled.deinit();
    try expectMiss(gpa, disabled, key);

    var name_buffer: [file_name_len]u8 = undefined;
    const name = Sidecar.fileName(&name_buffer, key);
    try tmp.dir.deleteFile(io, name);
    disabled.store(key, "payload");
    try testing.expect(!entryPathExists(&tmp, io, name));
}

test "below min_size does not store" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);
    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 100 });
    defer sidecar.deinit();

    var name_buffer: [file_name_len]u8 = undefined;
    const below = testKey(.{ 3, 3, 3, 3, 3, 3, 3, 3 }, 99);
    sidecar.store(below, "payload");
    try testing.expect(!entryPathExists(&tmp, io, Sidecar.fileName(&name_buffer, below)));
    try expectMiss(gpa, sidecar, below);

    const at = testKey(.{ 5, 5, 5, 5, 5, 5, 5, 5 }, 100);
    sidecar.store(at, "payload");
    try testing.expect(entryPathExists(&tmp, io, Sidecar.fileName(&name_buffer, at)));
    const entry = sidecar.lookup(at) orelse return error.TestExpectedEntry;
    entry.deinit(gpa);
}

test "two different paths do not collide" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);
    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 0 });
    defer sidecar.deinit();

    const stat_info: StatInfo = .{ .device = 1, .inode = 2, .mtime_ns = 3, .size = 0 };
    const first = try makeKey(gpa, io, "one/file.json", stat_info, format_version);
    const second = try makeKey(gpa, io, "two/file.json", stat_info, format_version);
    const again = try makeKey(gpa, io, "./one/file.json", stat_info, format_version);
    try testing.expect(!mem.eql(u8, &first.path_hash, &second.path_hash));
    try testing.expectEqualSlices(u8, &first.path_hash, &again.path_hash);

    sidecar.store(first, "first");
    try expectMiss(gpa, sidecar, second);
}

test "overwriting an entry with a new key works" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);
    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 0 });
    defer sidecar.deinit();

    const old = testKey(.{ 6, 6, 6, 6, 6, 6, 6, 6 }, 10);
    var new = old;
    new.mtime_ns += 1;
    sidecar.store(old, "old payload");
    sidecar.store(new, "new payload");

    const entry = sidecar.lookup(new) orelse return error.TestExpectedEntry;
    defer entry.deinit(gpa);
    try testing.expectEqualSlices(u8, "new payload", entry.payload);
    try expectMiss(gpa, sidecar, old);
}

test "a successful store leaves no temp file behind" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);
    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = cache_dir, .min_size = 0 });
    defer sidecar.deinit();

    sidecar.store(testKey(.{ 8, 8, 8, 8, 8, 8, 8, 8 }, 8), "payload");

    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |dir_entry| {
        try testing.expect(mem.indexOf(u8, dir_entry.name, ".tmp-") == null);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "a failed store leaves no trace and does not panic" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try testCacheDir(gpa, &tmp);
    defer gpa.free(cache_dir);

    // The cache directory path is a regular file, so creating the directory
    // fails. The store must swallow that and leave the file untouched.
    try tmp.dir.writeFile(io, .{ .sub_path = "blocked", .data = "keep me" });
    const blocked = try std.fs.path.join(gpa, &.{ cache_dir, "blocked" });
    defer gpa.free(blocked);

    var sidecar = Sidecar.init(gpa, io, .{ .cache_dir = blocked, .min_size = 0 });
    defer sidecar.deinit();
    const key = testKey(.{ 0, 0, 0, 0, 0, 0, 0, 0 }, 16);
    sidecar.store(key, "payload");
    try expectMiss(gpa, sidecar, key);

    const data = try tmp.dir.readFileAlloc(io, "blocked", gpa, .unlimited);
    defer gpa.free(data);
    try testing.expectEqualStrings("keep me", data);
}

test "cache directory resolution order" {
    const gpa = testing.allocator;

    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    try environ.put("XDG_CACHE_HOME", "/xdg");
    try environ.put("HOME", "/home/person");

    const from_environ = try cacheDir(gpa, .{ .environ = &environ });
    defer gpa.free(from_environ);
    try testing.expectEqualStrings("/xdg/scry", from_environ);

    const explicit = try cacheDir(gpa, .{ .cache_dir = "/explicit", .environ = &environ });
    defer gpa.free(explicit);
    try testing.expectEqualStrings("/explicit", explicit);

    try testing.expect(environ.swapRemove("XDG_CACHE_HOME"));
    const from_home = try cacheDir(gpa, .{ .environ = &environ });
    defer gpa.free(from_home);
    try testing.expectEqualStrings("/home/person/.cache/scry", from_home);

    try testing.expect(environ.swapRemove("HOME"));
    try testing.expectError(error.CacheDirUnavailable, cacheDir(gpa, .{ .environ = &environ }));
}
