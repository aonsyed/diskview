//! Scan history: an append-only JSONL record of every completed scan and
//! removal batch, one line per event, so disk usage over time can be
//! charted and a cleanup can be audited after the fact.
//!
//! File: $XDG_STATE_HOME/diskview/history.jsonl (fallback
//! ~/.local/state/diskview/), soft-rotated to history.jsonl.1 when it
//! passes the configured size. Every line is one of:
//!
//!   {"ts":…,"host":…,"root":…,"bytes":…,"apparent":…,"files":…,
//!    "entries":…,"elapsed_ms":…,"cached":…}
//!   {"ts":…,"event":"clean","host":…,"root":…,"mode":…,"count":…,
//!    "bytes_freed":…}
//!
//! Lines are written with the same escaping rule as everywhere else
//! (invalid UTF-8 becomes U+FFFD), and read back with a fixed-order
//! extractor: the writer is ours, so field order is known. A line that
//! has lost structure — a torn final write — is skipped.

const std = @import("std");
const builtin = @import("builtin");

/// The same platform switch `main.zig` makes; the imports are the same
/// files either way.
const platform = switch (builtin.os.tag) {
    .linux => @import("platform/linux.zig"),
    .macos => @import("platform/macos.zig"),
    .windows => @import("platform/windows.zig"),
    else => @compileError("diskview runs on Linux, macOS and Windows"),
};

pub const ScanRecord = struct {
    ts: i64,
    host: []const u8,
    root: []const u8,
    bytes: u64,
    apparent: u64,
    files: u64,
    entries: u64,
    elapsed_ms: u64,
    cached: bool,
};

pub const EventRecord = struct {
    ts: i64,
    host: []const u8,
    event: []const u8, // "clean" or "rm"
    root: []const u8,
    mode: []const u8, // "trash" or "permanent"
    count: u64,
    bytes_freed: u64,
};

/// One parsed history line, either kind. Strings are owned by the
/// allocator passed to `parseLine` / `loadAll`.
pub const Record = union(enum) {
    scan: ScanRecord,
    event: EventRecord,
};

/// Appends one scan record as a JSONL line.
pub fn appendScan(state_file: [:0]const u8, rotation_bytes: u64, record: ScanRecord) !void {
    var body: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer body.deinit();
    const w = &body.writer;

    try w.writeAll("{\"ts\":");
    try w.print("{d}", .{record.ts});
    try w.writeAll(",\"host\":");
    try writeEscaped(w, record.host);
    try w.writeAll(",\"root\":");
    try writeEscaped(w, record.root);
    try w.print(",\"bytes\":{d},\"apparent\":{d},\"files\":{d},\"entries\":{d},\"elapsed_ms\":{d},\"cached\":{}}}\n", .{
        record.bytes,
        record.apparent,
        record.files,
        record.entries,
        record.elapsed_ms,
        record.cached,
    });

    try appendLine(state_file, rotation_bytes, body.written());
}

/// Appends one removal-batch record.
pub fn appendEvent(state_file: [:0]const u8, rotation_bytes: u64, record: EventRecord) !void {
    var body: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer body.deinit();
    const w = &body.writer;

    try w.writeAll("{\"ts\":");
    try w.print("{d}", .{record.ts});
    try w.writeAll(",\"event\":");
    try writeEscaped(w, record.event);
    try w.writeAll(",\"host\":");
    try writeEscaped(w, record.host);
    try w.writeAll(",\"root\":");
    try writeEscaped(w, record.root);
    try w.writeAll(",\"mode\":");
    try writeEscaped(w, record.mode);
    try w.print(",\"count\":{d},\"bytes_freed\":{d}}}\n", .{ record.count, record.bytes_freed });

    try appendLine(state_file, rotation_bytes, body.written());
}

/// Appends pre-rendered JSONL bytes after rotating the file if it has
/// grown past the soft limit. The parent folder is created on demand —
/// the state dir usually doesn't exist until the first scan.
///
/// Each line also carries `"prev"`, a hash of the line before it: the
/// log is a chain, and `history verify` can tell where it was edited.
fn appendLine(state_file: [:0]const u8, rotation_bytes: u64, line: []const u8) !void {
    createParentFolders(state_file);

    const previous = lastLineHash(state_file);

    rotateIfNeeded(state_file, rotation_bytes);

    const fd = try platform.openAppend(state_file);
    defer platform.close(fd);

    var full: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer full.deinit();

    // `line` ends with `}` and a newline; the chain field goes inside
    // the closing brace.
    const body = line[0 .. line.len - 2];
    try full.writer.writeAll(body);
    try full.writer.writeAll(",\"prev\":\"");
    try full.writer.print("{x:0>16}", .{previous orelse 0});
    try full.writer.writeAll("\"}\n");

    var written: usize = 0;
    const bytes = full.written();
    while (written < bytes.len) {
        written += try platform.write(fd, bytes[written..]);
    }
}

/// `lineHash` is what a chain link holds: a hash of the whole line,
/// newline included, as it lies in the file.
pub fn lineHash(line: []const u8) u64 {
    return std.hash.Wyhash.hash(0, line);
}

/// `lastLineHash` hashes the file's last complete line, or answers null
/// for a file without one.
fn lastLineHash(state_file: [:0]const u8) ?u64 {
    const contents = platform.mapFile(state_file) catch {
        return null;
    };
    defer platform.unmapFile(contents);

    return lastLineOf(contents);
}

/// `lastLineOf` hashes the last complete line in `contents`: the run
/// of bytes from after the second-to-last newline through the last one.
pub fn lastLineOf(contents: []const u8) ?u64 {
    if (contents.len == 0 or contents[contents.len - 1] != '\n') {
        return null;
    }

    const end = contents.len - 1; // The final newline, excluded.
    if (end == 0) {
        return null;
    }

    const start = if (std.mem.findScalarLast(u8, contents[0..end], '\n')) |newline|
        newline + 1
    else
        0;

    if (start >= end) {
        return null;
    }

    return lineHash(contents[start .. end + 1]);
}

/// `VerifyResult` is what `history verify` found.
pub const VerifyResult = struct {
    lines: usize = 0,
    /// The first line whose link doesn't match, 1-based, or null.
    broken_at: ?usize = null,
};

/// `verifyChain` walks the lines of one file and checks every link
/// against the hash of the line before it. The first line of a file
/// links to the file that was rotated before it, so it isn't checked
/// here.
pub fn verifyChain(contents: []const u8) VerifyResult {
    var result: VerifyResult = .{};

    var previous: ?[]const u8 = null;
    var position: usize = 0;

    while (std.mem.indexOfScalarPos(u8, contents, position, '\n')) |newline| {
        const line = contents[position .. newline + 1];
        position = newline + 1;
        result.lines += 1;

        if (previous) |before| {
            const expected = lineHash(before);
            const found = prevField(line);
            if (found == null or found.? != expected) {
                result.broken_at = result.lines;
                return result;
            }
        }

        previous = line;
    }

    return result;
}

/// `prevField` reads the line's `"prev"` link, or null without one.
fn prevField(line: []const u8) ?u64 {
    const key = "\"prev\":\"";
    const at = std.mem.indexOf(u8, line, key) orelse return null;
    const rest = line[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return std.fmt.parseInt(u64, rest[0..end], 16) catch null;
}

/// `createParentFolders` makes every missing folder above `path`, one
/// `createFolder` per prefix, errors ignored (an existing folder is an
/// error; a real failure surfaces when the file open fails).
fn createParentFolders(path: [:0]const u8) void {
    var index: usize = 0;

    while (std.mem.indexOfScalarPos(u8, path, index + 1, '/')) |slash| {
        if (slash > index + 1 or (index == 0 and slash > 0)) {
            const prefix = std.fmt.allocPrintSentinel(
                std.heap.page_allocator,
                "{s}",
                .{path[0..slash]},
                0,
            ) catch return;
            defer std.heap.page_allocator.free(prefix);

            platform.createFolder(prefix) catch {};
        }

        index = slash;
    }
}

fn rotateIfNeeded(state_file: [:0]const u8, rotation_bytes: u64) void {
    const status = platform.statPath(state_file) orelse {
        return; // No file yet: nothing to rotate.
    };

    if (status.size < rotation_bytes) {
        return;
    }

    const rotated = std.fmt.allocPrintSentinel(
        std.heap.page_allocator,
        "{s}.1",
        .{state_file},
        0,
    ) catch {
        return;
    };
    defer std.heap.page_allocator.free(rotated);

    // A failed rotation only means this line lands in a slightly larger
    // file; the next append tries again.
    platform.rename(state_file, rotated) catch {};
}

/// JSON string escaping for history lines: quotes, backslashes and
/// control characters escaped; invalid UTF-8 bytes become U+FFFD, the
/// same rule the page's names follow.
fn writeEscaped(w: *std.Io.Writer, bytes: []const u8) !void {
    try w.writeByte('"');

    var index: usize = 0;
    var bad: [3]u8 = .{ 0xEF, 0xBF, 0xBD };

    while (index < bytes.len) {
        const byte = bytes[index];

        switch (byte) {
            '"' => {
                try w.writeAll("\\\"");
                index += 1;
            },
            '\\' => {
                try w.writeAll("\\\\");
                index += 1;
            },
            '\n' => {
                try w.writeAll("\\n");
                index += 1;
            },
            '\r' => {
                try w.writeAll("\\r");
                index += 1;
            },
            '\t' => {
                try w.writeAll("\\t");
                index += 1;
            },
            else => {
                if (byte < 0x20) {
                    try w.print("\\u{x:0>4}", .{byte});
                    index += 1;
                    continue;
                }

                if (byte < 0x80) {
                    try w.writeByte(byte);
                    index += 1;
                    continue;
                }

                // A multi-byte sequence is copied whole when it is valid
                // UTF-8, else one replacement character replaces the one
                // bad lead byte.
                const length = std.unicode.utf8ByteSequenceLength(byte) catch {
                    try w.writeAll(&bad);
                    index += 1;
                    continue;
                };

                if (index + length > bytes.len or
                    !std.unicode.utf8ValidateSlice(bytes[index .. index + length]))
                {
                    try w.writeAll(&bad);
                    index += 1;
                    continue;
                }

                try w.writeAll(bytes[index .. index + length]);
                index += length;
            },
        }
    }

    try w.writeByte('"');
}

// ── Reading ──

/// Parses one history line into an owned record, or null for a line
/// that has lost structure (a torn final write).
pub fn parseLine(allocator: std.mem.Allocator, line: []const u8) !?Record {
    const ts = extractInt(line, "\"ts\":") orelse {
        return null;
    };
    const host = (try extractString(allocator, line, "\"host\":")) orelse {
        return null;
    };

    if (std.mem.indexOf(u8, line, "\"event\":") != null) {
        const event = (try extractString(allocator, line, "\"event\":")) orelse {
            allocator.free(host);
            return null;
        };
        const mode = (try extractString(allocator, line, "\"mode\":")) orelse "";
        const root = (try extractString(allocator, line, "\"root\":")) orelse "";

        return .{ .event = .{
            .ts = @intCast(ts),
            .host = host,
            .event = event,
            .root = root,
            .mode = mode,
            .count = extractInt(line, "\"count\":") orelse 0,
            .bytes_freed = extractInt(line, "\"bytes_freed\":") orelse 0,
        } };
    }

    const root = (try extractString(allocator, line, "\"root\":")) orelse {
        // A torn line: what was extracted so far goes back, or the
        // garbage-eating test run leaks one string per line.
        allocator.free(host);
        return null;
    };

    return .{ .scan = .{
        .ts = @intCast(ts),
        .host = host,
        .root = root,
        .bytes = extractInt(line, "\"bytes\":") orelse 0,
        .apparent = extractInt(line, "\"apparent\":") orelse 0,
        .files = extractInt(line, "\"files\":") orelse 0,
        .entries = extractInt(line, "\"entries\":") orelse 0,
        .elapsed_ms = extractInt(line, "\"elapsed_ms\":") orelse 0,
        .cached = extractBool(line, "\"cached\":") orelse false,
    } };
}

fn extractInt(line: []const u8, key: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, line, key) orelse {
        return null;
    };
    const rest = line[at + key.len ..];

    var end: usize = 0;
    while (end < rest.len and rest[end] >= '0' and rest[end] <= '9') : (end += 1) {}

    if (end == 0) {
        return null;
    }

    return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
}

fn extractBool(line: []const u8, key: []const u8) ?bool {
    const at = std.mem.indexOf(u8, line, key) orelse {
        return null;
    };
    const rest = line[at + key.len ..];

    if (std.mem.startsWith(u8, rest, "true")) {
        return true;
    }
    if (std.mem.startsWith(u8, rest, "false")) {
        return false;
    }
    return null;
}

/// Reads the string value at `key` into an owned allocation. The writer
/// only ever emits the escapes handled here.
fn extractString(allocator: std.mem.Allocator, line: []const u8, key: []const u8) !?[]const u8 {
    const at = std.mem.indexOf(u8, line, key) orelse {
        return null;
    };
    var rest = line[at + key.len ..];

    if (rest.len == 0 or rest[0] != '"') {
        return null;
    }
    rest = rest[1..];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;

    while (index < rest.len) {
        const byte = rest[index];

        if (byte == '"') {
            return try out.toOwnedSlice(allocator);
        }

        if (byte == '\\' and index + 1 < rest.len) {
            const esc = rest[index + 1];
            switch (esc) {
                '"' => try out.append(allocator, '"'),
                '\\' => try out.append(allocator, '\\'),
                'n' => try out.append(allocator, '\n'),
                'r' => try out.append(allocator, '\r'),
                't' => try out.append(allocator, '\t'),
                'u' => {
                    if (index + 6 <= rest.len) {
                        const code = std.fmt.parseInt(u21, rest[index + 2 .. index + 6], 16) catch 0xFFFD;
                        var encoded: [4]u8 = undefined;
                        const length = std.unicode.utf8Encode(code, &encoded) catch blk: {
                            encoded[0] = 0xEF;
                            encoded[1] = 0xBF;
                            encoded[2] = 0xBD;
                            break :blk 3;
                        };
                        try out.appendSlice(allocator, encoded[0..length]);
                        index += 6;
                        continue;
                    }
                    try out.append(allocator, esc);
                },
                else => try out.append(allocator, esc),
            }
            index += 2;
            continue;
        }

        try out.append(allocator, byte);
        index += 1;
    }

    return null; // Unterminated string: a torn line, skipped.
}

/// Reads every record from the history file, oldest first. Torn or
/// malformed lines are skipped; each returned record is owned by the
/// allocator. A missing file returns an empty slice.
pub fn loadAll(allocator: std.mem.Allocator, path: [:0]const u8) ![]Record {
    const contents = platform.mapFile(path) catch |err| {
        return err;
    };
    defer platform.unmapFile(contents);

    var records: std.ArrayList(Record) = .empty;
    errdefer records.deinit(allocator);

    var lines = std.mem.splitScalar(u8, contents, '\n');

    while (lines.next()) |line| {
        if (line.len == 0) {
            continue;
        }
        if (try parseLine(allocator, line)) |record| {
            try records.append(allocator, record);
        }
    }

    return records.toOwnedSlice(allocator);
}

pub fn freeRecords(allocator: std.mem.Allocator, records: []Record) void {
    for (records) |record| {
        switch (record) {
            .scan => |scan| {
                allocator.free(scan.host);
                allocator.free(scan.root);
            },
            .event => |event| {
                allocator.free(event.host);
                allocator.free(event.event);
                allocator.free(event.root);
                allocator.free(event.mode);
            },
        }
    }
    allocator.free(records);
}

// ── Tests ──

const testing = std.testing;

test "parse line: scan record round trip" {
    const line = "{\"ts\":1700000000,\"host\":\"box\",\"root\":\"/home/u\"," ++
        "\"bytes\":123456,\"apparent\":111111,\"files\":42,\"entries\":99," ++
        "\"elapsed_ms\":250,\"cached\":false}";

    const record = (try parseLine(testing.allocator, line)) orelse {
        return error.TestUnexpectedResult;
    };
    // `freeRecords` frees the strings and the slice they sit in, so the
    // record goes into a slice of its own first.
    const records = try testing.allocator.dupe(Record, &.{record});
    defer freeRecords(testing.allocator, records);

    switch (record) {
        .scan => |scan| {
            try testing.expectEqual(@as(i64, 1700000000), scan.ts);
            try testing.expectEqualStrings("box", scan.host);
            try testing.expectEqualStrings("/home/u", scan.root);
            try testing.expectEqual(@as(u64, 123456), scan.bytes);
            try testing.expectEqual(@as(u64, 99), scan.entries);
            try testing.expect(scan.cached == false);
        },
        .event => return error.TestUnexpectedResult,
    }
}

test "parse line: event record round trip" {
    const line = "{\"ts\":1700000001,\"event\":\"clean\",\"host\":\"box\"," ++
        "\"root\":\"/\",\"mode\":\"trash\",\"count\":3,\"bytes_freed\":999}";

    const record = (try parseLine(testing.allocator, line)) orelse {
        return error.TestUnexpectedResult;
    };
    const records = try testing.allocator.dupe(Record, &.{record});
    defer freeRecords(testing.allocator, records);

    switch (record) {
        .event => |event| {
            try testing.expectEqualStrings("clean", event.event);
            try testing.expectEqualStrings("trash", event.mode);
            try testing.expectEqual(@as(u64, 3), event.count);
            try testing.expectEqual(@as(u64, 999), event.bytes_freed);
        },
        .scan => return error.TestUnexpectedResult,
    }
}

test "parse line: torn and garbage lines yield null" {
    try testing.expect((try parseLine(testing.allocator, "")) == null);
    try testing.expect((try parseLine(testing.allocator, "{\"ts\":")) == null);
    try testing.expect((try parseLine(testing.allocator, "not json at all")) == null);
    try testing.expect((try parseLine(testing.allocator, "{\"ts\":123,\"host\":\"x\",\"root\":")) == null);
}

test "escape: quotes, backslashes, control bytes, bad utf8" {
    var body: std.Io.Writer.Allocating = .init(testing.allocator);
    defer body.deinit();

    try writeEscaped(&body.writer, "a\"b\\c\nd\x01é\xffx");

    try testing.expectEqualStrings(
        "\"a\\\"b\\\\c\\nd\\u0001\xc3\xa9\u{FFFD}x\"",
        body.written(),
    );
}

test "parse line: escaped path round trip" {
    const line = "{\"ts\":1,\"host\":\"h\",\"root\":\"/home/u/my “weird” dir\"," ++
        "\"bytes\":1,\"apparent\":1,\"files\":0,\"entries\":0,\"elapsed_ms\":0,\"cached\":false}";

    const record = (try parseLine(testing.allocator, line)) orelse {
        return error.TestUnexpectedResult;
    };
    const records = try testing.allocator.dupe(Record, &.{record});
    defer freeRecords(testing.allocator, records);

    switch (record) {
        .scan => |scan| try testing.expectEqualStrings("/home/u/my “weird” dir", scan.root),
        .event => return error.TestUnexpectedResult,
    }
}
