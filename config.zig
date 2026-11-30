//! Configuration and cleanup policy.
//!
//! Two user-facing files, both line-based, both hand-parsed (Zig 0.16
//! ships no TOML/INI parser, and std.json was deliberately kept out of
//! this binary):
//!
//!   ~/.config/diskview/config.conf   settings: [clean], [history]
//!   ~/.config/diskview/policy.conf   the cleanup policy: allow/deny rules
//!
//! Policy grammar, one directive per line, `#` comments:
//!
//!   allow tag cache,build,logs    by classification tag (comma list)
//!   allow path ~/.cache/**        by glob: * within a segment, ** across
//!   deny  tag models              deny always wins over allow
//!   deny  path ~/.ollama/**
//!   min-age 7d                    per-file mtime gate for allow rules
//!   mode trash | permanent
//!
//! A `~` at the start of a path expands to the home directory. No other
//! expansion happens: environment variables are never read from policy
//! files, so a hijacked variable cannot point a rule at a protected path.
//! Deny always wins. The hard refusals in removal.zig sit above all of
//! this and are never affected by any file.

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

// ── Paths ──

/// Where diskview keeps its files, resolved once at startup.
///   cache  — snapshots (default ~/.cache/diskview, XDG_CACHE_HOME honored)
///   config — config.conf and policy.conf (default ~/.config/diskview)
///   state  — history.jsonl and locks (default ~/.local/state/diskview)
pub const PathSet = struct {
    home: [:0]const u8,
    cache_dir: [:0]const u8,
    config_dir: [:0]const u8,
    state_dir: [:0]const u8,

    /// Windows variant: the caller derives %LOCALAPPDATA% / %APPDATA%
    /// bases and passes them instead of the XDG ones.
    pub fn resolve(
        allocator: std.mem.Allocator,
        home: [:0]const u8,
        cache_base: []const u8,
        config_base: []const u8,
        state_base: []const u8,
    ) !PathSet {
        return .{
            .home = home,
            .cache_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/diskview", .{cache_base}, 0),
            .config_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/diskview", .{config_base}, 0),
            .state_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/diskview", .{state_base}, 0),
        };
    }

    pub fn history_file(set: *const PathSet, allocator: std.mem.Allocator) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(allocator, "{s}/history.jsonl", .{set.state_dir}, 0);
    }

    pub fn policy_file(set: *const PathSet, allocator: std.mem.Allocator) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(allocator, "{s}/policy.conf", .{set.config_dir}, 0);
    }

    pub fn settings_file(set: *const PathSet, allocator: std.mem.Allocator) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(allocator, "{s}/config.conf", .{set.config_dir}, 0);
    }

    pub fn lock_file(set: *const PathSet, allocator: std.mem.Allocator) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(allocator, "{s}/clean.lock", .{set.state_dir}, 0);
    }
};

// ── Settings (config.conf) ──

pub const CleanMode = enum { trash, permanent };

/// One user-defined folder name and the tag it gets.
pub const ClassifyName = struct { name: []const u8, tag_index: u8 };

/// The tag count, for the per-tag age table. classify.zig owns the
/// names; config.zig only needs how many there are.
pub const tag_count = 11;

pub const Settings = struct {
    // [scan]
    scan_root: ?[]const u8 = null,
    scan_threads: usize = 0, // 0 = the platform default
    scan_skip: []const []const u8 = &.{}, // globs; pruned, never read
    scan_max_depth: u32 = 0, // 0 = unlimited
    scan_io_uring: bool = false,
    scan_incremental: bool = false,

    // [server]
    server_port: u16 = 0, // 0 = the default 8093
    server_read_only: bool = false,
    server_allow_hosts: []const []const u8 = &.{},

    // [clean]
    clean_mode: CleanMode = .trash,
    clean_min_age_seconds: u32 = 0,
    /// A plan that would take more than this percent of the scanned tree
    /// refuses; 0 disables the check. See SECURITY.md's blast radius.
    clean_max_fraction: u32 = 25,

    /// [ages] — per-tag minimum age in seconds, 0 = unset (the general
    /// min-age applies). Indexed by classify tag.
    tag_ages: [tag_count]u32 = @splat(0),

    // [classify]
    /// Folder names the user tags by hand: `[classify] cache = mycache`.
    classify_names: []const ClassifyName = &.{},

    // [history]
    history_enabled: bool = true,
    history_rotation_bytes: u64 = 5 * 1024 * 1024,

    // [security]
    /// Refuse to run when the policy file is group- or world-writable
    /// instead of warning. Off by default: warn is the gentle default.
    security_safe_perms: bool = false,

    /// The per-tag age for `tag`, falling back to the general min-age.
    pub fn minAgeFor(settings: *const Settings, tag_index: u8) u32 {
        const age = settings.tag_ages[tag_index];
        return if (age != 0) age else settings.clean_min_age_seconds;
    }

    pub fn load(allocator: std.mem.Allocator, path: [:0]const u8) !Settings {
        const contents = try readWholeFile(path);
        defer freeContents(contents);
        return parseSettings(allocator, contents) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => blk: {
                logBadFile(path);
                break :blk Settings{};
            },
        };
    }
};

/// A bad config file never stops the tool: defaults apply and the reason
/// lands on stderr. Only out-of-memory propagates.
///
/// The message goes straight to descriptor 2, as every other log line in
/// diskview does. `std.debug.print` would pull the whole of `std.Io`
/// Threaded — its DNS lookups, process spawning and file locking, about
/// 100 KB — in for one line.
fn logBadFile(path: [:0]const u8) void {
    var buffer: [4 * 1024]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "diskview: ignoring unreadable config {s}\n", .{path}) catch {
        return;
    };

    _ = platform.write(2, message) catch {};
}

var map_keepalive: ?[]const u8 = null;

fn readWholeFile(path: [:0]const u8) ![]const u8 {
    const mapped = platform.mapFile(path) catch |err| {
        return err;
    };
    // Mapped pages stay valid until unmapped, and config files are small;
    // the process keeps them for its lifetime rather than tracking unmaps.
    map_keepalive = mapped;
    return mapped;
}

fn freeContents(_: []const u8) void {
    // See readWholeFile: mapped config contents are intentionally kept.
}

/// Parses config.conf's text. Unknown keys and sections are ignored; a
/// malformed value makes the whole file fall back to defaults (fail
/// closed — a typo should not half-apply). `skip` and `allow-host` are
/// the one deliberate exception to the duplicate-key rule: each line
/// adds one pattern.
pub fn parseSettings(allocator: std.mem.Allocator, contents: []const u8) !Settings {
    var settings: Settings = .{};
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(std.heap.page_allocator);

    var skip_list: std.ArrayList([]const u8) = .empty;
    var hosts_list: std.ArrayList([]const u8) = .empty;
    var classify_list: std.ArrayList(ClassifyName) = .empty;

    var section: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, contents, '\n');

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') {
            continue;
        }

        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse return error.BadConfig;
            section = std.mem.trim(u8, line[1..end], " \t");
            continue;
        }

        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.BadConfig;
        const key = std.mem.trim(u8, line[0..equals], " \t");
        const value = std.mem.trim(u8, line[equals + 1 ..], " \t");

        const full_key = if (section) |sec|
            try std.fmt.allocPrint(std.heap.page_allocator, "{s}.{s}", .{ sec, key })
        else
            try std.fmt.allocPrint(std.heap.page_allocator, "{s}", .{key});
        const repeatable = (section != null and std.mem.eql(u8, section.?, "scan") and std.mem.eql(u8, key, "skip")) or
            (section != null and std.mem.eql(u8, section.?, "server") and std.mem.eql(u8, key, "allow-host")) or
            (section != null and std.mem.eql(u8, section.?, "classify"));
        if (seen.contains(full_key) and !repeatable) {
            std.heap.page_allocator.free(full_key);
            return error.BadConfig;
        }
        try seen.put(std.heap.page_allocator, full_key, {});
        if (section) |sec| {
            if (std.mem.eql(u8, sec, "scan")) {
                if (std.mem.eql(u8, key, "root")) {
                    settings.scan_root = try allocator.dupe(u8, value);
                    continue;
                }
                if (std.mem.eql(u8, key, "threads")) {
                    settings.scan_threads = std.fmt.parseInt(usize, value, 10) catch return error.BadConfig;
                    continue;
                }
                if (std.mem.eql(u8, key, "skip")) {
                    try skip_list.append(allocator, try allocator.dupe(u8, value));
                    continue;
                }
                if (std.mem.eql(u8, key, "max-depth")) {
                    settings.scan_max_depth = std.fmt.parseInt(u32, value, 10) catch return error.BadConfig;
                    continue;
                }
                if (std.mem.eql(u8, key, "io-uring")) {
                    settings.scan_io_uring = parseBool(value) orelse return error.BadConfig;
                    continue;
                }
                if (std.mem.eql(u8, key, "incremental")) {
                    settings.scan_incremental = parseBool(value) orelse return error.BadConfig;
                    continue;
                }
            }
            if (std.mem.eql(u8, sec, "server")) {
                if (std.mem.eql(u8, key, "port")) {
                    settings.server_port = std.fmt.parseInt(u16, value, 10) catch return error.BadConfig;
                    continue;
                }
                if (std.mem.eql(u8, key, "read-only")) {
                    settings.server_read_only = parseBool(value) orelse return error.BadConfig;
                    continue;
                }
                if (std.mem.eql(u8, key, "allow-host")) {
                    try hosts_list.append(allocator, try allocator.dupe(u8, value));
                    continue;
                }
            }
            if (std.mem.eql(u8, sec, "clean")) {
                if (std.mem.eql(u8, key, "mode")) {
                    settings.clean_mode = parseMode(value) orelse return error.BadConfig;
                    continue;
                }
                if (std.mem.eql(u8, key, "min-age")) {
                    // parseAgeDays answers days; the gate is seconds.
                    // Saturating: 5 billion days clamps, it doesn't wrap.
                    const days = parseAgeDays(value) orelse return error.BadConfig;
                    settings.clean_min_age_seconds = days *| 86400;
                    continue;
                }
                if (std.mem.eql(u8, key, "max-fraction")) {
                    settings.clean_max_fraction = std.fmt.parseInt(u32, value, 10) catch return error.BadConfig;
                    continue;
                }
            }
            if (std.mem.eql(u8, sec, "classify")) {
                // Every key is a tag name; the value lists folder names.
                const tag_index = tagIndexByName(key) orelse return error.BadConfig;
                var names = std.mem.tokenizeAny(u8, value, ", \t");
                while (names.next()) |name_raw| {
                    try classify_list.append(allocator, .{
                        .name = try allocator.dupe(u8, name_raw),
                        .tag_index = tag_index,
                    });
                }
                continue;
            }
            if (std.mem.eql(u8, sec, "ages")) {
                const tag_index = tagIndexByName(key) orelse return error.BadConfig;
                const days = parseAgeDays(value) orelse return error.BadConfig;
                settings.tag_ages[tag_index] = days *| 86400;
                continue;
            }
            if (std.mem.eql(u8, sec, "history")) {
                if (std.mem.eql(u8, key, "enabled")) {
                    settings.history_enabled = parseBool(value) orelse return error.BadConfig;
                    continue;
                }
                if (std.mem.eql(u8, key, "rotation-mb")) {
                    const mb = std.fmt.parseInt(u32, value, 10) catch {
                        return error.BadConfig;
                    };
                    if (mb == 0) {
                        return error.BadConfig;
                    }
                    settings.history_rotation_bytes = @as(u64, mb) * 1024 * 1024;
                    continue;
                }
            }
            if (std.mem.eql(u8, sec, "security")) {
                if (std.mem.eql(u8, key, "require-safe-policy-perms")) {
                    settings.security_safe_perms = parseBool(value) orelse return error.BadConfig;
                    continue;
                }
            }
        }
    }

    settings.scan_skip = try skip_list.toOwnedSlice(allocator);
    settings.server_allow_hosts = try hosts_list.toOwnedSlice(allocator);
    settings.classify_names = try classify_list.toOwnedSlice(allocator);

    return settings;
}

/// `tagIndexByName` maps a config key in `[ages]` to its classify tag
/// index, so the config file can say `cache = 30d`. Unknown names fail
/// the file: a typo'd tag would silently never age.
fn tagIndexByName(name: []const u8) ?u8 {
    const names = [_][]const u8{ "cache", "build", "logs", "deps", "trash", "models", "code", "docs", "media", "git", "other" };
    for (names, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, name)) {
            return @intCast(index);
        }
    }
    return null;
}

/// `checkSettings` answers what `config --check` reports: every key the
/// parser would ignore, because it is unknown. A typo like
/// `rotaton-mb` silently does nothing today; this names it.
pub fn checkSettings(allocator: std.mem.Allocator, contents: []const u8) ![]const []const u8 {
    var unknown: std.ArrayList([]const u8) = .empty;

    const known = [_][]const u8{
        "scan.root",       "scan.threads",                    "scan.skip",     "scan.max-depth", "scan.io-uring", "scan.incremental",
        "server.port",     "server.read-only",                "server.allow-host",
        "clean.mode",      "clean.min-age",                   "clean.max-fraction",
        "history.enabled", "history.rotation-mb",
        "security.require-safe-policy-perms",
    };

    var section: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, contents, '\n');

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') {
            continue;
        }

        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            section = std.mem.trim(u8, line[1..end], " \t");
            continue;
        }

        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..equals], " \t");

        var is_known = false;
        if (section) |sec| {
            if (std.mem.eql(u8, sec, "ages") or std.mem.eql(u8, sec, "classify")) {
                is_known = tagIndexByName(key) != null;
            } else {
                const full_key = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ sec, key });
                for (known) |candidate| {
                    if (std.mem.eql(u8, candidate, full_key)) {
                        is_known = true;
                        break;
                    }
                }
            }
        }

        if (!is_known) {
            const name = if (section) |sec|
                try std.fmt.allocPrint(allocator, "{s}.{s}", .{ sec, key })
            else
                try allocator.dupe(u8, key);
            try unknown.append(allocator, name);
        }
    }

    return unknown.toOwnedSlice(allocator);
}

fn parseMode(value: []const u8) ?CleanMode {
    if (std.mem.eql(u8, value, "trash")) {
        return .trash;
    }
    if (std.mem.eql(u8, value, "permanent")) {
        return .permanent;
    }
    return null;
}

fn parseBool(value: []const u8) ?bool {
    const truthy = [_][]const u8{ "true", "yes", "on", "1" };
    const falsy = [_][]const u8{ "false", "no", "off", "0" };

    for (truthy) |t| {
        if (std.mem.eql(u8, value, t)) {
            return true;
        }
    }
    for (falsy) |f| {
        if (std.mem.eql(u8, value, f)) {
            return false;
        }
    }
    return null;
}

/// Days as a bare number ("7") or with a "d" suffix ("7d"). Hours and
/// minutes can be added later; days is what cleanup policies say.
pub fn parseAgeDays(value: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) {
        return null;
    }

    if (trimmed[trimmed.len - 1] == 'd') {
        return std.fmt.parseInt(u32, trimmed[0 .. trimmed.len - 1], 10) catch null;
    }

    return std.fmt.parseInt(u32, trimmed, 10) catch null;
}

// ── Policy (policy.conf) ──

pub const Policy = struct {
    allow_tags: []const []const u8 = &.{},
    deny_tags: []const []const u8 = &.{},
    allow_paths: []const []const u8 = &.{},
    deny_paths: []const []const u8 = &.{},
    min_age_seconds: u32 = 0,
    mode: CleanMode = .trash,

    /// The decision for one candidate path with classification tag `tag`.
    /// Hard refusals (removal.zig's Guard) sit above this and are checked
    /// elsewhere; deny always wins here.
    pub fn decides(p: *const Policy, path: []const u8, tag: []const u8) bool {
        return !p.denies(path, tag) and p.allows(path, tag);
    }

    /// `denies` is the deny half alone: a path-glob or tag match in a
    /// deny rule. `diskview rm` uses this — an explicit rm is its own
    /// allow, only a blacklist stops it.
    pub fn denies(p: *const Policy, path: []const u8, tag: []const u8) bool {
        for (p.deny_paths) |pattern| {
            if (matchGlob(pattern, path)) {
                return true;
            }
        }
        for (p.deny_tags) |deny_tag| {
            if (std.mem.eql(u8, deny_tag, tag)) {
                return true;
            }
        }
        return false;
    }

    /// `allows` is the allow half alone.
    pub fn allows(p: *const Policy, path: []const u8, tag: []const u8) bool {
        for (p.allow_paths) |pattern| {
            if (matchGlob(pattern, path)) {
                return true;
            }
        }
        for (p.allow_tags) |allow_tag| {
            if (std.mem.eql(u8, allow_tag, tag)) {
                return true;
            }
        }
        return false;
    }

    /// Loads and parses the policy file. A malformed policy refuses to
    /// run (fail closed): callers treat error.BadConfig as fatal.
    pub fn load(allocator: std.mem.Allocator, path: [:0]const u8, home: []const u8) !Policy {
        const contents = try readWholeFile(path);
        return parsePolicy(allocator, contents, home);
    }

    /// Loads the admin floor file: null when absent, refuse when it
    /// tries to grant anything.
    pub fn loadFloor(allocator: std.mem.Allocator, path: [:0]const u8, home: []const u8) !?Policy {
        const contents = try readWholeFile(path);
        return try parseFloorPolicy(allocator, contents, home);
    }
};

pub const PolicyError = error{ BadConfig, OutOfMemory };

/// `parseFloorPolicy` reads the admin-owned floor file
/// (`/etc/diskview/policy.deny`): deny rules only. An `allow` in the
/// floor is refused, loudly — the floor is the one file a user cannot
/// write, and it must never become a backdoor that grants anything.
pub fn parseFloorPolicy(allocator: std.mem.Allocator, contents: []const u8, home: []const u8) PolicyError!Policy {
    var deny_tags: std.ArrayList([]const u8) = .empty;
    var deny_paths: std.ArrayList([]const u8) = .empty;

    errdefer {
        for (deny_tags.items) |item| allocator.free(item);
        for (deny_paths.items) |item| allocator.free(item);
        deny_tags.deinit(allocator);
        deny_paths.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, contents, '\n');

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') {
            continue;
        }

        var words = std.mem.tokenizeAny(u8, line, " \t");
        const verb = words.next() orelse return error.BadConfig;

        if (!std.mem.eql(u8, verb, "deny")) {
            return error.BadConfig; // The floor denies; it never grants.
        }

        const kind = words.next() orelse return error.BadConfig;
        const value = std.mem.trim(u8, words.rest(), " \t");
        if (value.len == 0) {
            return error.BadConfig;
        }

        if (std.mem.eql(u8, kind, "tag")) {
            var tags = std.mem.tokenizeScalar(u8, value, ',');
            while (tags.next()) |tag_raw| {
                const tag = std.mem.trim(u8, tag_raw, " \t");
                if (tag.len == 0) {
                    return error.BadConfig;
                }
                try deny_tags.append(allocator, try allocator.dupe(u8, tag));
            }
            continue;
        }

        if (std.mem.eql(u8, kind, "path")) {
            try deny_paths.append(allocator, try expandHome(allocator, value, home));
            continue;
        }

        return error.BadConfig;
    }

    return .{
        .deny_tags = try deny_tags.toOwnedSlice(allocator),
        .deny_paths = try deny_paths.toOwnedSlice(allocator),
    };
}

/// `mergeFloors` layers the admin floor's denies under the user's
/// policy. Deny wins inside one file already; this makes deny win
/// across files: what the floor denies, no user rule can reach.
pub fn mergeFloors(allocator: std.mem.Allocator, user: Policy, floor: ?Policy) !Policy {
    const f = floor orelse return user;

    var deny_tags: std.ArrayList([]const u8) = .empty;
    var deny_paths: std.ArrayList([]const u8) = .empty;
    try deny_tags.appendSlice(allocator, user.deny_tags);
    try deny_paths.appendSlice(allocator, user.deny_paths);
    try deny_tags.appendSlice(allocator, f.deny_tags);
    try deny_paths.appendSlice(allocator, f.deny_paths);

    return .{
        .allow_tags = user.allow_tags,
        .deny_tags = try deny_tags.toOwnedSlice(allocator),
        .allow_paths = user.allow_paths,
        .deny_paths = try deny_paths.toOwnedSlice(allocator),
        .min_age_seconds = user.min_age_seconds,
        .mode = user.mode,
    };
}

pub fn parsePolicy(allocator: std.mem.Allocator, contents: []const u8, home: []const u8) PolicyError!Policy {
    var policy: Policy = .{};
    var allow_tags: std.ArrayList([]const u8) = .empty;
    var deny_tags: std.ArrayList([]const u8) = .empty;
    var allow_paths: std.ArrayList([]const u8) = .empty;
    var deny_paths: std.ArrayList([]const u8) = .empty;
    var saw_directive = false;

    // A malformed line refuses the whole file; the entries appended so
    // far — and the lists' own backing arrays — are freed on the way
    // out. On success the lists are emptied by `toOwnedSlice` and these
    // run as no-ops.
    errdefer {
        for (allow_tags.items) |item| allocator.free(item);
        for (deny_tags.items) |item| allocator.free(item);
        for (allow_paths.items) |item| allocator.free(item);
        for (deny_paths.items) |item| allocator.free(item);
        allow_tags.deinit(allocator);
        deny_tags.deinit(allocator);
        allow_paths.deinit(allocator);
        deny_paths.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, contents, '\n');

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') {
            continue;
        }

        var words = std.mem.tokenizeAny(u8, line, " \t");
        const verb = words.next() orelse return error.BadConfig;

        if (std.mem.eql(u8, verb, "allow") or std.mem.eql(u8, verb, "deny")) {
            const kind = words.next() orelse return error.BadConfig;
            const value = words.rest();
            const trimmed_value = std.mem.trim(u8, value, " \t");
            if (trimmed_value.len == 0) {
                return error.BadConfig;
            }

            saw_directive = true;

            if (std.mem.eql(u8, kind, "tag")) {
                var tags = std.mem.tokenizeScalar(u8, trimmed_value, ',');
                while (tags.next()) |tag_raw| {
                    const tag = std.mem.trim(u8, tag_raw, " \t");
                    if (tag.len == 0) {
                        return error.BadConfig;
                    }
                    const owned = try allocator.dupe(u8, tag);
                    if (std.mem.eql(u8, verb, "allow")) {
                        try allow_tags.append(allocator, owned);
                    } else {
                        try deny_tags.append(allocator, owned);
                    }
                }
                continue;
            }

            if (std.mem.eql(u8, kind, "path")) {
                const expanded = try expandHome(allocator, trimmed_value, home);
                if (std.mem.eql(u8, verb, "allow")) {
                    try allow_paths.append(allocator, expanded);
                } else {
                    try deny_paths.append(allocator, expanded);
                }
                continue;
            }

            return error.BadConfig;
        }

        if (std.mem.eql(u8, verb, "min-age")) {
            const value = std.mem.trim(u8, words.rest(), " \t");
            policy.min_age_seconds = (parseAgeDays(value) orelse return error.BadConfig) *| 86400;
            saw_directive = true;
            continue;
        }

        if (std.mem.eql(u8, verb, "mode")) {
            const value = std.mem.trim(u8, words.rest(), " \t");
            policy.mode = parseMode(value) orelse return error.BadConfig;
            saw_directive = true;
            continue;
        }

        return error.BadConfig;
    }

    policy.allow_tags = try allow_tags.toOwnedSlice(allocator);
    policy.deny_tags = try deny_tags.toOwnedSlice(allocator);
    policy.allow_paths = try allow_paths.toOwnedSlice(allocator);
    policy.deny_paths = try deny_paths.toOwnedSlice(allocator);

    // An empty policy allows nothing, which is correct; an empty file is
    // equally fine. Only a file of garbage errors per line.
    return policy;
}

// ── Glob matching ──

/// Matches a path against a policy pattern:
///   `*`   any run of characters except `/`
///   `**`  any run of characters, separators included
///   `?`   one character, not `/`
/// Everything else is literal. A pattern is matched against the whole
/// path, so `~/.cache/**` allows everything under the cache and nothing
/// beside it.
pub fn matchGlob(pattern: []const u8, path: []const u8) bool {
    // `dir/**` also matches `dir` itself: the `/` before `**` is
    // optional when the path stops at the parent.
    if (std.mem.startsWith(u8, pattern, "/**") and path.len == 0) {
        return true;
    }

    return globHere(pattern, path);
}

fn globHere(pattern: []const u8, path: []const u8) bool {
    var p = pattern;
    var s = path;

    while (true) {
        if (p.len == 0) {
            return s.len == 0;
        }

        // `dir/**` covers `dir` itself: a `/` followed by `**` at the
        // end of the pattern matches the end of the path. Anywhere else
        // in the path, the `/` must land on a real separator —
        // `.cache/**` must not swallow `.cache2/x`, which the old
        // unbounded shortcut did.
        if (std.mem.startsWith(u8, p, "/**")) {
            if (s.len == 0) {
                return true;
            }
            if (s[0] == '/') {
                // Consume the separator on both sides; the `**` itself
                // stays in the pattern for the branch below. (Stripping
                // two here would leave one `*` and lose the crossing.)
                return globHere(p[1..], s[1..]);
            }
            return false;
        }

        if (std.mem.startsWith(u8, p, "**")) {
            const rest = p[2..];
            if (rest.len == 0) {
                return true;
            }

            // Try every split point, separators included.
            var index: usize = 0;
            while (index <= s.len) : (index += 1) {
                if (globHere(rest, s[index..])) {
                    return true;
                }
                if (index < s.len and s[index] == '/') {
                    // `/` can also be consumed by `**` itself.
                    index += 1;
                    if (globHere(rest, s[index..])) {
                        return true;
                    }
                    continue;
                }
            }
            return false;
        }

        if (std.mem.startsWith(u8, p, "*")) {
            const rest = p[1..];
            var index: usize = 0;
            while (index <= s.len) : (index += 1) {
                if (globHere(rest, s[index..])) {
                    return true;
                }
                if (index == s.len or s[index] == '/') {
                    return false;
                }
            }
            return false;
        }

        if (std.mem.startsWith(u8, p, "?")) {
            if (s.len == 0 or s[0] == '/') {
                return false;
            }
            p = p[1..];
            s = s[1..];
            continue;
        }

        const char = p[0];
        if (s.len == 0 or s[0] != char) {
            return false;
        }
        p = p[1..];
        s = s[1..];
    }
}

/// `~/rest` becomes `<home>/rest`; a bare `~` becomes the home. Anything
/// else passes through unchanged.
pub fn expandHome(allocator: std.mem.Allocator, pattern: []const u8, home: []const u8) PolicyError![]const u8 {
    if (std.mem.eql(u8, pattern, "~")) {
        return allocator.dupe(u8, home);
    }

    if (std.mem.startsWith(u8, pattern, "~/")) {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ home, pattern[2..] }) catch
            error.OutOfMemory;
    }

    return allocator.dupe(u8, pattern);
}

// ── Tests ──

const testing = std.testing;

test "glob: double star crosses directories" {
    try testing.expect(matchGlob("/home/u/.cache/**", "/home/u/.cache/npm/x/y"));
    try testing.expect(matchGlob("/home/u/.cache/**", "/home/u/.cache"));
    try testing.expect(!matchGlob("/home/u/.cache/**", "/home/u/.cache2/x"));
    try testing.expect(!matchGlob("/home/u/.cache/**", "/home/u/.cache2"));
    try testing.expect(!matchGlob("/home/u/.cache/**", "/home/u/other/x"));
}

test "glob: single star stays in one segment" {
    try testing.expect(matchGlob("/home/u/*.log", "/home/u/app.log"));
    try testing.expect(!matchGlob("/home/u/*.log", "/home/u/sub/app.log"));
    try testing.expect(matchGlob("/home/u/*.log", "/home/u/.log"));
}

test "glob: question mark matches one non-separator character" {
    try testing.expect(matchGlob("/tmp/a?c", "/tmp/abc"));
    try testing.expect(!matchGlob("/tmp/a?c", "/tmp/ac"));
    try testing.expect(!matchGlob("/tmp/a?c", "/tmp/a/c"));
}

test "glob: bare double star matches everything" {
    try testing.expect(matchGlob("**", "/any/thing/at.all"));
    try testing.expect(matchGlob("**", ""));
}

test "glob: literal characters are exact" {
    try testing.expect(matchGlob("/opt/x", "/opt/x"));
    try testing.expect(!matchGlob("/opt/x", "/opt/xy"));
    try testing.expect(!matchGlob("/opt/x", "/opt"));
}

test "policy parse: tags, paths, deny wins" {
    const allocator = testing.allocator;
    const contents =
        \\allow tag cache,build
        \\allow path ~/scratch/**
        \\deny path ~/.cache/huggingface/**
        \\deny tag models
        \\min-age 7d
        \\mode permanent
    ;

    var policy = try parsePolicy(allocator, contents, "/home/u");
    defer {
        for (policy.allow_tags) |item| allocator.free(item);
        for (policy.allow_paths) |item| allocator.free(item);
        for (policy.deny_tags) |item| allocator.free(item);
        for (policy.deny_paths) |item| allocator.free(item);
        allocator.free(policy.allow_tags);
        allocator.free(policy.allow_paths);
        allocator.free(policy.deny_tags);
        allocator.free(policy.deny_paths);
    }

    try testing.expectEqual(@as(usize, 2), policy.allow_tags.len);
    try testing.expectEqualStrings("cache", policy.allow_tags[0]);
    try testing.expectEqualStrings("/home/u/scratch/**", policy.allow_paths[0]);
    try testing.expectEqualStrings("/home/u/.cache/huggingface/**", policy.deny_paths[0]);
    try testing.expectEqual(@as(u32, 7 * 86400), policy.min_age_seconds);
    try testing.expect(policy.mode == .permanent);

    // Deny wins over allow and over tags.
    try testing.expect(!policy.decides("/home/u/.cache/huggingface/x", "cache"));
    try testing.expect(!policy.decides("/any/path", "models"));
    try testing.expect(policy.decides("/home/u/.cache/npm/_cacache", "cache"));
    try testing.expect(policy.decides("/home/u/scratch/tmp/old", "other"));
    // No rule: not allowed.
    try testing.expect(!policy.decides("/home/u/Documents/thesis.pdf", "docs"));
}

test "policy floor: deny-only, merged under the user's file" {
    const allocator = testing.allocator;

    const floor = try parseFloorPolicy(allocator, "deny tag models\ndeny path /var/lib/docker/**\n", "/h");
    defer {
        for (floor.deny_tags) |item| allocator.free(item);
        for (floor.deny_paths) |item| allocator.free(item);
        allocator.free(floor.deny_tags);
        allocator.free(floor.deny_paths);
    }

    // The floor grants nothing: its allow halves are empty by type.
    try testing.expectEqual(@as(usize, 0), floor.allow_tags.len);
    try testing.expectEqual(@as(usize, 0), floor.allow_paths.len);

    // The user allows models; the floor denies them, and deny wins.
    const user = Policy{ .allow_tags = &.{ "cache", "models" } };
    var merged = try mergeFloors(allocator, user, floor);
    defer {
        allocator.free(merged.deny_tags);
        allocator.free(merged.deny_paths);
    }

    try testing.expect(merged.allow_tags.len == 2); // the user's allows stand
    try testing.expect(!merged.decides("/home/u/.ollama/x", "models")); // the floor stops it
    try testing.expect(merged.decides("/home/u/Caches/x", "cache")); // untouched
    try testing.expect(!merged.decides("/var/lib/docker/overlay/x", "cache"));
}

test "policy floor: any grant refuses" {
    const allocator = testing.allocator;
    try testing.expectError(error.BadConfig, parseFloorPolicy(allocator, "allow tag cache\n", "/h"));
    try testing.expectError(error.BadConfig, parseFloorPolicy(allocator, "mode permanent\n", "/h"));
    try testing.expectError(error.BadConfig, parseFloorPolicy(allocator, "deny\n", "/h"));
    try testing.expectError(error.BadConfig, parseFloorPolicy(allocator, "nonsense\n", "/h"));
}

test "policy parse: garbage refuses" {
    const allocator = testing.allocator;
    try testing.expectError(error.BadConfig, parsePolicy(allocator, "nonsense line\n", "/h"));
    try testing.expectError(error.BadConfig, parsePolicy(allocator, "allow\n", "/h"));
    try testing.expectError(error.BadConfig, parsePolicy(allocator, "allow tag\n", "/h"));
    try testing.expectError(error.BadConfig, parsePolicy(allocator, "allow path ~/x\nmode sometimes\n", "/h"));
}

test "policy parse: empty file allows nothing and is fine" {
    const allocator = testing.allocator;
    var policy = try parsePolicy(allocator, "# just a comment\n\n", "/h");
    defer {
        for (policy.allow_tags) |item| allocator.free(item);
        for (policy.allow_paths) |item| allocator.free(item);
        for (policy.deny_tags) |item| allocator.free(item);
        for (policy.deny_paths) |item| allocator.free(item);
        allocator.free(policy.allow_tags);
        allocator.free(policy.allow_paths);
        allocator.free(policy.deny_tags);
        allocator.free(policy.deny_paths);
    }
    try testing.expect(!policy.decides("/anything", "cache"));
}

test "settings parse: sections and keys" {
    const allocator = testing.allocator;
    const contents =
        \\[clean]
        \\mode = permanent
        \\min-age = 14d
        \\[history]
        \\enabled = no
        \\rotation-mb = 10
        \\# a comment
        \\[unknown-section]
        \\whatever = 1
    ;

    const settings = try parseSettings(allocator, contents);
    try testing.expect(settings.clean_mode == .permanent);
    try testing.expectEqual(@as(u32, 14 * 86400), settings.clean_min_age_seconds);
    try testing.expect(settings.history_enabled == false);
    try testing.expectEqual(@as(u64, 10 * 1024 * 1024), settings.history_rotation_bytes);
}

test "settings parse: malformed value falls back to defaults" {
    const allocator = testing.allocator;
    try testing.expectError(error.BadConfig, parseSettings(allocator, "[clean]\nmode = sometimes\n"));
    try testing.expectError(error.BadConfig, parseSettings(allocator, "[clean]\nmode = trash\nmode = permanent\n"));
    try testing.expectError(error.BadConfig, parseSettings(allocator, "no equals sign\n"));

    const defaults = try parseSettings(allocator, "# empty\n");
    try testing.expect(defaults.clean_mode == .trash);
    try testing.expect(defaults.history_enabled == true);
}

test "age parse: bare number and d suffix" {
    try testing.expectEqual(@as(u32, 0), parseAgeDays("0").?);
    try testing.expectEqual(@as(u32, 7), parseAgeDays("7d").?);
    try testing.expectEqual(@as(u32, 30), parseAgeDays("30").?);
    try testing.expect(parseAgeDays("d") == null);
    try testing.expect(parseAgeDays("7h") == null);
    try testing.expect(parseAgeDays("") == null);
}
