//! Process and lockfile probes for the cleanup engine: before an
//! app-cache candidate is removed, this answers whether the app that
//! owns the cache is running or holds a lock file — and when it can't
//! tell, it says so. A probe that can't finish never counts as "safe"
//! (Mole's rule): the caller skips the candidate.
//!
//! The per-platform `ownerRunning` walks /proc on Linux, proc_listpids
//! on macOS and Toolhelp32Snapshot on Windows. The lockfile check tries
//! to flock (Linux/macOS) or exclusively open (Windows) the lock file
//! a browser or editor keeps — Chrome's `lockfile`, Firefox's
//! `parent.lock`, etc.

const std = @import("std");
const builtin = @import("builtin");
const platform = switch (builtin.os.tag) {
    .linux => @import("platform/linux.zig"),
    .macos => @import("platform/macos.zig"),
    .windows => @import("platform/windows.zig"),
    else => @compileError("diskview runs on Linux, macOS and Windows"),
};

/// An owner: the process names that indicate the app is running, plus
/// the lock files it holds while it is. Both are optional; at least
/// one should be present for a probe to be meaningful.
pub const Owner = struct {
    process_names: []const []const u8 = &.{},
    lock_files: []const [*:0]const u8 = &.{},
};

/// `ownerBusy` tells whether any process matching `owner` is running
/// or any of its lock files is held. When the probe can't finish (the
/// process list is unreadable), it returns true — the caller skips the
/// candidate. Unknown is never safe.
pub fn ownerBusy(owner: Owner) bool {
    if (owner.process_names.len > 0) {
        const running = platform.ownerRunning(std.heap.page_allocator, owner.process_names) orelse {
            return true; // Unknown: never safe.
        };

        if (running) {
            return true;
        }
    }

    for (owner.lock_files) |lock| {
        // Chromium's SingletonLock is a symlink whose target ends with
        // the holding pid (`host-PID`), so the holding test is whether
        // that pid lives — not whether the file can be locked.
        var link_buffer: [1024]u8 = undefined;
        if (platform.readLink(lock, &link_buffer)) |target| {
            if (singletonPid(target)) |pid| {
                if (platform.pidAlive(pid)) {
                    return true;
                }
                continue; // A stale singleton lock: nobody holds it.
            }
        }

        if (platform.lockHeld(lock)) {
            return true;
        }
    }

    return false;
}

/// `singletonPid` reads the pid a Chromium SingletonLock carries:
/// everything after the target's last `-`. Null when there is none —
/// a plain string, or a link to somewhere else.
fn singletonPid(target: []const u8) ?i32 {
    const dash = std.mem.lastIndexOfScalar(u8, target, '-') orelse return null;
    return std.fmt.parseInt(i32, target[dash + 1 ..], 10) catch null;
}

/// `pathOwned` tells whether a cache path belongs to a known app that
/// might be running. It walks the rules table to find the owner for
/// the path's leaf names and returns the owner's probes, or null when
/// no rule matches.
///
/// The table maps cache-directory names to their owning processes —
/// the same names the classification tables use, because the cleanup
/// engine asks about exactly the paths classify.zig tags as caches.
const cache_owners = [_]CacheOwner{
    .{ .name = "chromium", .processes = &.{"chromium"} },
    .{ .name = "google-chrome", .processes = &.{"chrome"} },
    .{ .name = "BraveSoftware", .processes = &.{"brave"} },
    .{ .name = "microsoft-edge", .processes = &.{"msedge"} },
    .{ .name = "vivaldi", .processes = &.{"vivaldi-bin"} },
    .{ .name = "firefox", .processes = &.{"firefox"} },
    .{ .name = "zen", .processes = &.{"zen"} },
    .{ .name = "Code", .processes = &.{ "code", "electron[0-9]*" } },
    .{ .name = "VSCodium", .processes = &.{ "codium", "electron[0-9]*" } },
    .{ .name = "Cursor", .processes = &.{"cursor"} },
    .{ .name = "obsidian", .processes = &.{ "obsidian", "electron[0-9]*" } },
    .{ .name = "discord", .processes = &.{ "discord", "electron[0-9]*" } },
    .{ .name = "Slack", .processes = &.{"slack"} },
    .{ .name = "Signal", .processes = &.{ "signal-desktop", "electron[0-9]*" } },
    .{ .name = "Docker Desktop", .processes = &.{"Docker Desktop"} },
    .{ .name = "Postman", .processes = &.{"postman"} },
    .{ .name = "Homebrew", .processes = &.{} },
    .{ .name = "LarkShell", .processes = &.{"Feishu"} },
    .{ .name = "figma", .processes = &.{"figma"} },
};

const CacheOwner = struct {
    /// A directory-name fragment matched case-insensitively against
    /// each path component.
    name: []const u8,
    /// Process names whose running means the cache is in use.
    processes: []const []const u8,
};

/// `ownerFor` finds the probe for a cache path by matching the table
/// against its components, and derives the lock files that owner holds
/// while it runs: Chromium's SingletonLock in the config sibling of a
/// cache folder, Firefox's parent.lock inside its profile. Returns
/// null for paths that match no rule — those are cleaned without a
/// probe (they're generic `~/.cache/x` folders whose tools don't hold
/// locks).
pub fn ownerFor(allocator: std.mem.Allocator, path: []const u8) !?Owner {
    var components: std.ArrayList([]const u8) = .empty;
    defer components.deinit(allocator);

    // An absolute path's empty first component is the root, not a
    // name; the joins have to know to put the slash back.
    const absolute = path.len > 0 and path[0] == '/';

    var iterator = std.mem.tokenizeScalar(u8, path, '/');
    while (iterator.next()) |component| {
        try components.append(allocator, component);
    }

    for (components.items, 0..) |component, at| {
        for (cache_owners) |owner| {
            if (component.len != owner.name.len or
                !std.ascii.eqlIgnoreCase(component, owner.name))
            {
                continue;
            }

            var locks: std.ArrayList([*:0]const u8) = .empty;

            const owner_dir = try joinThrough(allocator, components.items, at, absolute);

            // The chromium family keeps its SingletonLock in the
            // *config* folder, one sibling over from a cache folder:
            // ~/.cache/google-chrome's lock is ~/.config/google-chrome/SingletonLock.
            if (isChromiumFamily(owner.name)) {
                if (at > 0 and std.mem.eql(u8, components.items[at - 1], ".cache")) {
                    const config_dir = try joinWithConfig(allocator, components.items, at, absolute);
                    try locks.append(allocator, try std.fmt.allocPrintSentinel(allocator, "{s}/SingletonLock", .{config_dir}, 0));
                    try locks.append(allocator, try std.fmt.allocPrintSentinel(allocator, "{s}/lockfile", .{config_dir}, 0));
                }
                // A path already inside the config folder probes its
                // own SingletonLock.
                try locks.append(allocator, try std.fmt.allocPrintSentinel(allocator, "{s}/SingletonLock", .{owner_dir}, 0));
            }

            // Firefox holds parent.lock inside its profile folder —
            // the component right after `firefox`.
            if (std.mem.eql(u8, owner.name, "firefox") and at + 1 < components.items.len) {
                const profile_dir = try joinThrough(allocator, components.items, at + 1, absolute);
                try locks.append(allocator, try std.fmt.allocPrintSentinel(allocator, "{s}/parent.lock", .{profile_dir}, 0));
            }

            return Owner{
                .process_names = owner.processes,
                .lock_files = try locks.toOwnedSlice(allocator),
            };
        }
    }

    return null;
}

fn isChromiumFamily(name: []const u8) bool {
    const family = [_][]const u8{ "chromium", "google-chrome", "BraveSoftware", "microsoft-edge", "vivaldi" };
    for (family) |member| {
        if (std.mem.eql(u8, member, name)) {
            return true;
        }
    }
    return false;
}

/// `joinThrough` joins the path's first `through + 1` components with
/// slashes — the prefix a lock file hangs off.
fn joinThrough(allocator: std.mem.Allocator, components: []const []const u8, through: usize, absolute: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (absolute) try out.append(allocator, '/');
    for (components[0 .. through + 1], 0..) |component, index| {
        if (index > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, component);
    }
    return out.toOwnedSlice(allocator);
}

/// `joinWithConfig` joins the path's components up to and including
/// `at`, with the component just before the owner renamed `.cache` →
/// `.config` — where the chromium family's locks live.
fn joinWithConfig(allocator: std.mem.Allocator, components: []const []const u8, at: usize, absolute: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (absolute) try out.append(allocator, '/');
    for (components[0 .. at + 1], 0..) |component, index| {
        if (index > 0) try out.append(allocator, '/');
        if (index == at - 1) {
            try out.appendSlice(allocator, ".config");
        } else {
            try out.appendSlice(allocator, component);
        }
    }
    return out.toOwnedSlice(allocator);
}

// ── Tests ──

const testing = std.testing;

test "cache owner table: browsers, editors, chat" {
    // `ownerFor` builds the lock paths in the caller's allocator, which
    // in production is an arena that lives for the run; the page
    // allocator stands in here the same way.
    const allocator = std.heap.page_allocator;

    const chrome = try ownerFor(allocator, "/home/u/.cache/google-chrome/Default/Cache");
    try testing.expect(chrome != null);
    try testing.expect(chrome.?.process_names.len > 0);
    // The chromium family's lock lives in the config sibling of the
    // cache folder.
    try testing.expect(chrome.?.lock_files.len >= 1);
    try testing.expectEqualStrings("/home/u/.config/google-chrome/SingletonLock", std.mem.span(chrome.?.lock_files[0]));

    const vscode = try ownerFor(allocator, "/home/u/.config/Code/CachedData");
    try testing.expect(vscode != null);

    const firefox = try ownerFor(allocator, "/home/u/.mozilla/firefox/abc123.default/Caches");
    try testing.expect(firefox != null);
    try testing.expect(firefox.?.lock_files.len == 1);
    try testing.expectEqualStrings("/home/u/.mozilla/firefox/abc123.default/parent.lock", std.mem.span(firefox.?.lock_files[0]));

    const unknown = try ownerFor(allocator, "/home/u/.cache/some-random-tool/junk");
    try testing.expect(unknown == null);
}

test "singleton pid: reads the pid after the last dash" {
    try testing.expectEqual(@as(i32, 4242), singletonPid("/some/host-4242").?);
    try testing.expect(singletonPid("/just/a/path") == null);
    try testing.expect(singletonPid("host-notanumber") == null);
}
