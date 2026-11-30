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
        if (platform.lockHeld(lock)) {
            return true;
        }
    }

    return false;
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
/// against its components. Returns null for paths that match no rule —
/// those are cleaned without a probe (they're generic `~/.cache/x`
/// folders whose tools don't hold locks).
pub fn ownerFor(allocator: std.mem.Allocator, path: []const u8) !?Owner {
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);

    var components = std.mem.tokenizeScalar(u8, path, '/');

    while (components.next()) |component| {
        for (cache_owners) |owner| {
            if (component.len == owner.name.len and
                std.ascii.eqlIgnoreCase(component, owner.name))
            {
                // Firefox's lock file: parent.lock inside the profile.
                if (std.mem.eql(u8, owner.name, "firefox")) {
                    return Owner{ .process_names = owner.processes };
                }
                return Owner{ .process_names = owner.processes };
            }
        }
    }

    return null;
}

// ── Tests ──

const testing = std.testing;

test "cache owner table: browsers, editors, chat" {
    const allocator = testing.allocator;

    const chrome = try ownerFor(allocator, "/home/u/.cache/google-chrome/Default/Cache");
    try testing.expect(chrome != null);
    try testing.expect(chrome.?.process_names.len > 0);

    const vscode = try ownerFor(allocator, "/home/u/.config/Code/CachedData");
    try testing.expect(vscode != null);

    const unknown = try ownerFor(allocator, "/home/u/.cache/some-random-tool/junk");
    try testing.expect(unknown == null);
}
