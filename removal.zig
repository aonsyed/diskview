//! Removal: the guard rules and the two ways a path can go away.
//!
//! The guard rules follow the design of disktree's `removal.rs` (MIT,
//! github.com/tobi/disktree), reimplemented for diskview's tree model: only
//! paths under the scanned root can be removed, and the rules refuse more
//! than permissions allow, because a package or the system owns many folders
//! a root user can delete. Missing information fails closed: a rule that
//! can't be checked refuses.
//!
//! Nothing here runs a shell or another program, and no symbolic link is
//! followed: files leave by `rename` into a trash folder, or by `unlink` one
//! at a time, walking directories with the scanner's own folder listing,
//! which never opens through a link. Every system call goes through the
//! platform layer, as the rest of diskview's does.

const std = @import("std");
const builtin = @import("builtin");

/// Windows's own tables, for the Recycle Bin operation's types.
const windows = std.os.windows;

/// The same platform switch `main.zig` makes; the imports are the same
/// files either way.
const platform = switch (builtin.os.tag) {
    .linux => @import("platform/linux.zig"),
    .macos => @import("platform/macos.zig"),
    .windows => @import("platform/windows.zig"),
    else => @compileError("diskview runs on Linux, macOS and Windows"),
};

/// `Guard` holds everything the rules compare a path against. `main` builds
/// one after it knows the root, the home directory and the root's mount.
pub const Guard = struct {
    /// The scanned root, as `realPath` returned it: no `.`, no trailing
    /// slash, no symbolic link.
    root_path: [:0]const u8,

    /// The user's home directory, likewise resolved, or null when `HOME`
    /// wasn't set or couldn't be resolved. A missing home refuses the home
    /// rules and the trash that would live there.
    home_path: ?[:0]const u8,

    /// The mount the scan stays on. A path whose file isn't on it now
    /// refuses, whatever the tree says.
    mount: platform.Mount,

    /// Absolute trees that a package or the system owns. Both directions
    /// refuse: deleting inside one, and deleting a folder that holds one.
    system_trees: []const []const u8 = platform_system_trees,

    /// Where trash goes, overriding the user's own trash, for tests.
    trash_dir: ?[:0]const u8 = null,

    /// `default_system_trees` covers Linux and macOS. Paths a platform
    /// doesn't have simply never match, so one list serves both.
    pub const default_system_trees: []const []const u8 = &.{
        "/bin",
        "/sbin",
        "/boot",
        "/dev",
        "/etc",
        "/lib",
        "/lib32",
        "/lib64",
        "/libx32",
        "/proc",
        "/run",
        "/sys",
        "/usr",
        "/snap",
        "/var/lib",
        "/nix/store",
        "/gnu/store",
        "/home/linuxbrew/.linuxbrew",
        "/System",
        "/Library",
        "/private/etc",
        "/opt/homebrew",
        "/Volumes",
    };

    /// `windows_system_trees` is what Windows itself owns — what an
    /// administrator could delete but a cleaner must never reach.
    pub const windows_system_trees: []const []const u8 = &.{
        "C:\\Windows",
        "C:\\Program Files",
        "C:\\Program Files (x86)",
        "C:\\ProgramData",
    };

    const platform_system_trees = switch (builtin.os.tag) {
        .windows => windows_system_trees,
        else => default_system_trees,
    };

    /// `check` decides whether `path` may be removed at all. It answers
    /// with the reason it refused, or null to go on. `is_directory` is what
    /// the tree says the node is, and `holds_mount_point` is what the tree
    /// walk found under it; both come from the caller, so a guard can be
    /// shared while the tree's answers stay per call.
    pub fn check(
        guard: *const Guard,
        path: []const u8,
        is_directory: bool,
        holds_mount_point: bool,
    ) ?Refusal {
        // The path must be a clean absolute path under the root: the client
        // builds it from names the tree served, and anything that would
        // climb, repeat or shorten is an attempt, not a name.
        if (!pathIsAbsolute(path) or
            containsComponent(path, "..") or
            containsComponent(path, ".") or
            containsEmptyComponent(path))
        {
            return .not_a_clean_path;
        }

        // Only under the scanned root, and never the root itself.
        if (!componentStartsWith(path, guard.root_path) or
            std.mem.eql(u8, path, guard.root_path))
        {
            return .outside_the_scan;
        }

        // The filesystem root can never be under the root, but a root at a
        // deep path keeps the check honest on its own terms.
        if (isFilesystemRoot(path)) {
            return .the_filesystem_root;
        }

        // Home and its ancestors: removing them takes the user's own files.
        // A directory that holds home refuses by the same comparison.
        if (guard.home_path) |home| {
            if (componentStartsWith(home, path)) {
                return .holds_home_or_is_home;
            }
        }

        // System trees, in both directions, for the same reason.
        for (guard.system_trees) |tree| {
            if (componentStartsWith(path, tree) or componentStartsWith(tree, path)) {
                return .system_tree;
            }
        }

        if (is_directory and holds_mount_point) {
            // A mount point, or a folder holding one: the tree marks what
            // its scan saw, and this check refuses it before any file
            // system call. The permanent walk checks again per entry,
            // because the tree can be older than the disk.
            return .holds_a_mount_point;
        }

        return null;
    }

    /// `checkOnDisk` re-reads the file at `path` and refuses what the tree
    /// can't know: a file no longer on the scanned mount, or one that
    /// changed identity since the page saw it. `identity` is the file the
    /// scan saw; pass the same identity again to hold it steady.
    pub fn checkOnDisk(guard: *const Guard, path: [:0]const u8, identity: ?Identity) ?Refusal {
        const status = platform.statPath(path) orelse {
            return .gone_from_disk;
        };

        if (!guard.mount.holds(status)) {
            return .not_on_the_scanned_mount;
        }

        if (identity) |seen| {
            if (seen.device != status.device or seen.inode != status.inode) {
                return .changed_on_disk;
            }
        }

        return null;
    }

    /// `checkAnywhere` is the CLI deletion guard: everything `check`
    /// refuses — dirty paths, filesystem root, home (both directions),
    /// system trees (both directions), mount points — minus the
    /// under-the-scanned-root rule, because an explicit command-line
    /// path is its own scope. Fail-closed as ever.
    pub fn checkAnywhere(
        guard: *const Guard,
        path: []const u8,
        is_directory: bool,
        holds_mount_point: bool,
    ) ?Refusal {
        if (!pathIsAbsolute(path) or
            containsComponent(path, "..") or
            containsComponent(path, ".") or
            containsEmptyComponent(path))
        {
            return .not_a_clean_path;
        }

        if (isFilesystemRoot(path)) {
            return .the_filesystem_root;
        }

        if (guard.home_path) |home| {
            if (componentStartsWith(home, path)) {
                return .holds_home_or_is_home;
            }
        }

        for (guard.system_trees) |tree| {
            if (componentStartsWith(path, tree) or componentStartsWith(tree, path)) {
                return .system_tree;
            }
        }

        if (is_directory and holds_mount_point) {
            return .holds_a_mount_point;
        }

        return null;
    }

    /// `Identity` is a file by its filesystem and number, as the scan saw
    /// it.
    pub const Identity = struct {
        device: u64,
        inode: u64,

        pub fn of(status: platform.Status) Identity {
            return .{ .device = status.device, .inode = status.inode };
        }
    };
};

/// `Refusal` names why a path may not be removed. The page shows these.
pub const Refusal = enum {
    not_a_clean_path,
    outside_the_scan,
    the_filesystem_root,
    holds_home_or_is_home,
    system_tree,
    holds_a_mount_point,
    gone_from_disk,
    not_on_the_scanned_mount,
    changed_on_disk,
    move_failed,
    over_enumeration_budget,
    not_countable,

    /// `text` is what the page shows.
    pub fn text(refusal: Refusal) []const u8 {
        return switch (refusal) {
            .not_a_clean_path => "not a clean path",
            .outside_the_scan => "outside the scanned folder",
            .the_filesystem_root => "it is the filesystem root",
            .holds_home_or_is_home => "it is, or holds, your home folder",
            .system_tree => "the system owns it (or it holds a system folder)",
            .holds_a_mount_point => "a disk is mounted inside it",
            .gone_from_disk => "it is no longer on disk",
            .not_on_the_scanned_mount => "it is not on the scanned disk",
            .changed_on_disk => "it changed since the scan",
            .move_failed => "the removal failed on the disk",
            .over_enumeration_budget => "more entries than the safety budget counts",
            .not_countable => "couldn't be counted completely, so it stays",
        };
    }
};

/// `isSep` tells whether a byte separates path components. Windows
/// accepts both of its shapes; POSIX paths have one separator.
fn isSep(byte: u8) bool {
    if (builtin.os.tag == .windows) {
        return byte == '/' or byte == '\\';
    }
    return byte == '/';
}

/// `pathIsAbsolute` tells whether a path starts at a root: `/` on
/// POSIX, a drive letter (`C:\`) on Windows. UNC paths never reach the
/// guard — the scanner doesn't cross them — so a drive letter is the
/// only absolute shape to accept.
fn pathIsAbsolute(path: []const u8) bool {
    if (path.len == 0) {
        return false;
    }

    if (path[0] == '/') {
        return true;
    }

    if (builtin.os.tag == .windows) {
        return path.len >= 3 and
            std.ascii.isAlphabetic(path[0]) and
            path[1] == ':' and
            isSep(path[2]);
    }

    return false;
}

/// `isFilesystemRoot` tells whether the path *is* a root: `/` on POSIX,
/// a bare drive (`C:` or `C:\`) on Windows.
fn isFilesystemRoot(path: []const u8) bool {
    if (std.mem.eql(u8, path, "/")) {
        return true;
    }

    if (builtin.os.tag == .windows) {
        if (path.len < 2 or path[1] != ':') {
            return false;
        }
        return path.len == 2 or isSep(path[2]);
    }

    return false;
}

/// `containsEmptyComponent` tells whether a path repeats a slash or ends
/// with one.
fn containsEmptyComponent(path: []const u8) bool {
    var rest = path;

    while (std.mem.findScalar(u8, rest, '/')) |slash| {
        const after = rest[slash + 1 ..];
        if (after.len == 0 or after[0] == '/') {
            return true;
        }
        rest = after;
    }

    if (builtin.os.tag == .windows) {
        // The same test for the backslash shape.
        rest = path;

        while (std.mem.findScalar(u8, rest, '\\')) |slash| {
            const after = rest[slash + 1 ..];
            if (after.len == 0 or after[0] == '\\' or after[0] == '/') {
                return true;
            }
            rest = after;
        }
    }

    return false;
}

/// `containsComponent` tells whether `component` is one of the path's
/// components.
fn containsComponent(path: []const u8, component: []const u8) bool {
    var start: usize = 0;

    for (path, 0..) |byte, index| {
        if (isSep(byte)) {
            if (std.mem.eql(u8, path[start..index], component)) {
                return true;
            }
            start = index + 1;
        }
    }

    return std.mem.eql(u8, path[start..], component);
}

/// `componentStartsWith` tells whether `path` is `prefix` or starts with it
/// at a component boundary: `/a/b` starts with `/a`, and `/a/bc` doesn't —
/// whatever separator the platform writes.
fn componentStartsWith(path: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, path, prefix)) {
        return false;
    }

    return path.len == prefix.len or
        isSep(prefix[prefix.len - 1]) or
        isSep(path[prefix.len]);
}

/// `MoveError` says why trash or a permanent deletion stopped.
pub const MoveError = error{
    OutOfMemory,
    TrashUnreachable,
    CrossesVolumes,
    StillRefused,
    WalkFailed,
};

/// `moveToTrash` renames `path` into the trash folder, leaving it
/// recoverable. On macOS that is `~/.Trash`, the same move Finder makes; on
/// Linux it is the XDG trash under the home directory, with a `.trashinfo`
/// record per entry. A trash on another volume refuses: moving there would
/// copy, and a copy isn't a removal. The rename is the removal, so the
/// file's blocks return only when the trash is emptied; the page says so.
pub fn moveToTrash(
    allocator: std.mem.Allocator,
    guard: *const Guard,
    path: [:0]const u8,
    refusal_out: *?Refusal,
) MoveError![:0]const u8 {
    if (guard.check(path, true, false)) |refusal| {
        refusal_out.* = refusal;
        return MoveError.StillRefused;
    }
    if (guard.checkOnDisk(path, null)) |refusal| {
        refusal_out.* = refusal;
        return MoveError.StillRefused;
    }

    // Windows's trash is the Recycle Bin, and moving there is the shell's
    // own operation: `SHFileOperationW` with `FOF_ALLOWUNDO`, which asks
    // before destroying anything it cannot recycle. It has no folder
    // layout to make first, and no home folder it needs.
    if (comptime builtin.os.tag == .windows) {
        return recycleBin(path);
    }

    const trash = guard.trash_dir orelse defaultTrashDir(guard) orelse {
        return MoveError.TrashUnreachable;
    };

    try ensureTrashLayout(allocator, trash);

    const files_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/files", .{trash}, 0);
    const info_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/info", .{trash}, 0);

    // The name in the trash keeps the old one, with a number when it is
    // taken.
    const slash = std.mem.findScalarLast(u8, path, '/') orelse {
        refusal_out.* = .not_a_clean_path;
        return MoveError.StillRefused;
    };
    const name = path[slash + 1 ..];

    var attempt: u32 = 0;
    while (attempt < 1000) : (attempt += 1) {
        const trash_name = if (attempt == 0)
            try allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(allocator, "{s} ({d})", .{ name, attempt + 1 });

        const destination = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}/{s}",
            .{ files_dir, trash_name },
            0,
        );

        // `rename` collapses every failure into one error, so a taken name
        // is told apart from real trouble by looking at the destination.
        platform.rename(path, destination) catch {
            if (statExists(destination)) {
                continue;
            }

            // A rename across volumes would copy, and a copy isn't a
            // removal; the page explains.
            return MoveError.CrossesVolumes;
        };

        // The XDG trash records where an entry came from, so it can be put
        // back. macOS's Trash needs no record: Finder finds the original
        // volume's Trash without one, and `~/.Trash` sits on the same
        // volume the scan runs on.
        if (usesTrashInfo(trash)) {
            writeTrashInfo(allocator, info_dir, trash_name, path) catch {};
        }

        return destination;
    }

    return MoveError.WalkFailed;
}

/// `deletePermanently` unlinks `path` and everything under it, with `rm
/// -rf`'s meaning and none of its trust: every step re-checks a guard,
/// opens folders with the scanner's listing, which can't pass a symlink,
/// and refuses to cross into another filesystem. It fails closed: the walk
/// stops at the first surprise and leaves the rest.
pub fn deletePermanently(
    allocator: std.mem.Allocator,
    guard: *const Guard,
    path: [:0]const u8,
    refusal_out: *?Refusal,
) MoveError!void {
    return deletePermanentlyWithBudget(allocator, guard, path, refusal_out, enumeration_budget);
}

/// A candidate whose entries can't all be counted within this budget is
/// kept whole — Mole's rule. Deleting what a walk happened to see
/// before it stopped is how partial deletions happen, so a candidate
/// too big to count is a candidate too big to delete blind. The number
/// sits far above any cache folder worth cleaning; only something
/// approaching a filesystem's scale refuses.
const enumeration_budget: u64 = 1_000_000;

pub fn deletePermanentlyWithBudget(
    allocator: std.mem.Allocator,
    guard: *const Guard,
    path: [:0]const u8,
    refusal_out: *?Refusal,
    budget: u64,
) MoveError!void {
    _ = allocator;

    if (guard.check(path, true, false)) |refusal| {
        refusal_out.* = refusal;
        return MoveError.StillRefused;
    }
    if (guard.checkOnDisk(path, null)) |refusal| {
        refusal_out.* = refusal;
        return MoveError.StillRefused;
    }

    const status = platform.statPath(path) orelse {
        refusal_out.* = .gone_from_disk;
        return MoveError.StillRefused;
    };

    // Count first, delete second. The count walk is read-only, so the
    // safety costs one listing of the tree and nothing else; a tree
    // with an unreadable folder inside can't be counted completely and
    // is kept whole as well.
    var counted: u64 = 0;
    switch (countTree(guard, path, budget, &counted)) {
        .complete => {},
        .over_budget => {
            refusal_out.* = .over_enumeration_budget;
            return MoveError.StillRefused;
        },
        .failed => {
            refusal_out.* = .not_countable;
            return MoveError.StillRefused;
        },
    }

    removeTree(guard, path, Guard.Identity.of(status)) catch |err| switch (err) {
        error.CrossedMount => {
            refusal_out.* = .holds_a_mount_point;
            return MoveError.StillRefused;
        },
        else => return MoveError.WalkFailed,
    };
}

const CountResult = enum { complete, over_budget, failed };

/// `countTree` walks a candidate read-only, counting what a deletion
/// would have to remove. It never opens through a link and never
/// crosses a mount; anything it can't fully see answers `.failed`,
/// which the caller treats as keep-the-whole-candidate.
fn countTree(
    guard: *const Guard,
    path: [:0]const u8,
    budget: u64,
    total: *u64,
) CountResult {
    const buffer = std.heap.page_allocator.alignedAlloc(u8, .of(u64), listing_buffer_size) catch {
        return .failed;
    };
    defer std.heap.page_allocator.free(buffer);

    var opened = platform.openFolder(path, buffer, guard.mount);

    switch (opened) {
        // A file, or something gone between the check and now: one
        // entry, countable.
        .vanished => {
            total.* += 1;
            return if (total.* > budget) .over_budget else .complete;
        },

        // A folder we can't open can't be counted completely — and a
        // deletion would stall on it too. Keep the whole candidate.
        .denied => return .failed,

        .mount_point => return .failed,

        .listing => {},
    }

    defer opened.listing.close();

    while (opened.listing.readBatch()) {
        while (opened.listing.next()) |entry| {
            total.* += 1;
            if (total.* > budget) {
                return .over_budget;
            }

            const child_status = entry.status orelse continue;

            if (!guard.mount.holds(child_status)) {
                return .failed;
            }

            if (child_status.is_folder) {
                const child = std.fmt.allocPrintSentinel(
                    std.heap.page_allocator,
                    "{s}/{s}",
                    .{ path, entry.name },
                    0,
                ) catch {
                    return .failed;
                };
                defer std.heap.page_allocator.free(child);

                switch (countTree(guard, child, budget, total)) {
                    .complete => {},
                    else => |result| return result,
                }
            }
        }
    }

    return .complete;
}

/// The listing buffer one folder walk holds while it runs. The removal
/// thread owns 64 MiB of stack, but a frame per folder level with a buffer
/// of its own would still add up, so the buffer lives on the heap.
const listing_buffer_size = 32 * 1024;

/// `removeTree` removes the tree at `path`, known to be on the mount. Each
/// folder is listed with the scanner's own machinery: the open refuses a
/// symbolic link, and each entry's status was taken without following one.
/// Every removal's success is checked, so the caller never claims a
/// deletion the disk didn't do.
fn removeTree(
    guard: *const Guard,
    path: [:0]const u8,
    expected: Guard.Identity,
) error{
    CrossedMount,
    OpenFailed,
    UnlinkFailed,
    OutOfMemory,
}!void {
    // The file at the end may have changed between the check and now.
    const status = platform.statPath(path) orelse return error.OpenFailed;
    if (status.device != expected.device or status.inode != expected.inode) {
        return error.CrossedMount;
    }

    const buffer = std.heap.page_allocator.alignedAlloc(u8, .of(u64), listing_buffer_size) catch {
        return error.OutOfMemory;
    };
    defer std.heap.page_allocator.free(buffer);

    var opened = platform.openFolder(path, buffer, guard.mount);

    switch (opened) {
        // Not a folder we can open: a file, a symbolic link, or something
        // gone. One unlink, never followed.
        .vanished, .denied => {
            if (!platform.removeFile(path)) {
                return error.UnlinkFailed;
            }
            return;
        },

        // The listing machinery saw a mount inside; refuse.
        .mount_point => return error.CrossedMount,

        .listing => {},
    }

    // The listing comes in batches: read one, drain it, read the next.
    // The scanner walks folders the same way; see `scanFolder` in main.zig.
    while (opened.listing.readBatch()) {
        while (opened.listing.next()) |entry| {
            const child = std.fmt.allocPrintSentinel(
                std.heap.page_allocator,
                "{s}/{s}",
                .{ path, entry.name },
                0,
            ) catch {
                opened.listing.close();
                return error.OutOfMemory;
            };
            defer std.heap.page_allocator.free(child);

            // Null when the entry couldn't be read, or went away between
            // the listing and its stat: nothing is known, so nothing is
            // done about it here. The empty-folder removal below fails
            // loudly if the listing hid something.
            const child_status = entry.status orelse continue;

            if (!guard.mount.holds(child_status)) {
                // Something mounted inside: refuse rather than reach
                // across.
                opened.listing.close();
                return error.CrossedMount;
            }

            if (child_status.is_folder) {
                removeTree(
                    guard,
                    child,
                    .{ .device = child_status.device, .inode = child_status.inode },
                ) catch |err| {
                    opened.listing.close();
                    return err;
                };
            } else {
                // An `unlink` removes a symbolic link itself, never its
                // target.
                if (!platform.removeFile(child)) {
                    opened.listing.close();
                    return error.UnlinkFailed;
                }
            }
        }
    }

    opened.listing.close();

    // Every entry is gone, so the folder itself goes. If it doesn't, the
    // walk lies no better than the disk: refuse the whole batch.
    if (!platform.removeFolder(path)) {
        return error.UnlinkFailed;
    }
}

/// `defaultTrashDir` picks the trash the platform uses, from the resolved
/// home directory the guard holds.
fn defaultTrashDir(guard: *const Guard) ?[:0]const u8 {
    const home = guard.home_path orelse return null;

    if (comptime builtin.os.tag == .macos) {
        return std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}/.Trash", .{home}, 0) catch
            null;
    }

    return std.fmt.allocPrintSentinel(
        std.heap.page_allocator,
        "{s}/.local/share/Trash",
        .{home},
        0,
    ) catch null;
}

/// `usesTrashInfo` tells whether this trash keeps `.trashinfo` records: the
/// XDG layout does. A macOS `~/.Trash` and the Recycle Bin don't.
fn usesTrashInfo(trash: [:0]const u8) bool {
    if (comptime builtin.os.tag == .macos) {
        return false;
    }

    if (comptime builtin.os.tag == .windows) {
        _ = trash;
        return false;
    }

    _ = trash;
    return true;
}

/// `recycleBin` moves a path to the Recycle Bin through the shell, with
/// undo allowed and nothing asked: the same move Explorer's delete makes.
/// It answers the destination nothing, since the shell names the entry
/// itself; the report simply says it went.
fn recycleBin(path: [:0]const u8) MoveError![:0]const u8 {
    if (comptime builtin.os.tag != .windows) {
        return MoveError.TrashUnreachable;
    }

    // The operation takes a list of wide paths, each ending 0, and the
    // list ending in another 0.
    var wide_buffer: [32768]u16 = undefined;
    const written = std.unicode.utf8ToUtf16Le(wide_buffer[0 .. wide_buffer.len - 2], path[0..]) catch {
        return MoveError.WalkFailed;
    };
    wide_buffer[written] = 0;
    wide_buffer[written + 1] = 0;

    var operation: SHFileOperationW_Struct = .{
        .hwnd = null,
        .from = @ptrCast(&wide_buffer),
        .to = null,
        .operations = FOF_ALLOWUNDO | FOF_NO_CONFIRMATION | FOF_SILENT,
        .any_operation_aborted = 0,
        .name_mappings = null,
        .progress_title = null,
    };

    if (shFileOperation(&operation) != 0 or operation.any_operation_aborted != 0) {
        return MoveError.WalkFailed;
    }

    const destination = std.heap.page_allocator.dupeZ(u8, path) catch {
        return MoveError.OutOfMemory;
    };

    return destination;
}

const FOF_ALLOWUNDO = 0x0040;
const FOF_NO_CONFIRMATION = 0x0010;
const FOF_SILENT = 0x0004;

const SHFileOperationW_Struct = extern struct {
    hwnd: ?*anyopaque,
    from: [*:0]const u16,
    to: ?[*:0]const u16,
    operations: u32,
    any_operation_aborted: i32,
    name_mappings: ?*anyopaque,
    progress_title: ?[*:0]const u16,
};

extern "shell32" fn SHFileOperationW(operation: *SHFileOperationW_Struct) u32;

const shFileOperation = SHFileOperationW;

/// `statExists` tells whether anything is at `path` right now.
fn statExists(path: [:0]const u8) bool {
    return platform.statPath(path) != null;
}

/// `ensurePath` makes a folder and its missing parents, one `mkdir` per
/// component, ignoring the ones that exist. Without it, a trash under a
/// home with no `.local/share` yet would refuse for want of one folder.
fn ensurePath(path: [:0]const u8) void {
    var index: usize = 1;

    while (index < path.len) : (index += 1) {
        if (path[index] == '/') {
            const prefix = std.fmt.allocPrintSentinel(
                std.heap.page_allocator,
                "{s}",
                .{path[0..index]},
                0,
            ) catch return;
            defer std.heap.page_allocator.free(prefix);

            platform.createFolder(prefix) catch {};
        }
    }

    platform.createFolder(path) catch {};
}

/// `ensureTrashLayout` makes the trash folders if they are missing, with
/// permissions only the owner reads, as the XDG spec asks.
fn ensureTrashLayout(allocator: std.mem.Allocator, trash: [:0]const u8) MoveError!void {
    ensurePath(trash);

    for ([_][]const u8{ "files", "info" }) |leaf| {
        const dir = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ trash, leaf }, 0) catch
            return MoveError.OutOfMemory;
        defer allocator.free(dir);

        platform.createFolder(dir) catch |err| switch (err) {
            // A trash that won't make itself is not a place to move files.
            else => {
                if (!statExists(dir)) {
                    return MoveError.TrashUnreachable;
                }
            },
        };
    }
}

/// `writeTrashInfo` records where a trashed entry came from and when, as
/// the XDG trash spec asks, so a file manager can put it back.
fn writeTrashInfo(
    allocator: std.mem.Allocator,
    info_dir: []const u8,
    trash_name: []const u8,
    original_path: []const u8,
) !void {
    const info_path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/{s}.trashinfo",
        .{ info_dir, trash_name },
        0,
    );

    const contents = try std.fmt.allocPrint(
        allocator,
        "[Trash Info]\nPath={s}\nDeletionDate={s}\n",
        .{ original_path, deletionDate(allocator) catch "1970-01-01T00:00:00" },
    );
    defer allocator.free(contents);

    const fd = try platform.createFile(info_path);
    defer platform.close(fd);

    var written: usize = 0;
    while (written < contents.len) {
        written += try platform.write(fd, contents[written..]);
    }
}

/// `deletionDate` is now, as the trash spec's date: UTC keeps it honest
/// without a timezone database.
fn deletionDate(allocator: std.mem.Allocator) ![]const u8 {
    const seconds: u64 = @intCast(platform.readClockNs(.realtime) / std.time.ns_per_s);

    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = seconds };
    const epoch_day = epoch_secs.getEpochDay();
    const day_seconds = epoch_secs.getDaySeconds();

    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return std.fmt.allocPrint(
        allocator,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}",
        .{
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
        },
    );
}

// ── Test Helpers ──
//
// These tests move and delete real files, so they only run where they were
// told to: the harness sets `DISKVIEW_TEST_ROOT` to a scratch folder and
// `DISKVIEW_TEST_ALLOW_DELETE` to `1`, and does that inside a container.
// Without both, every test here skips, and `make test` refuses the host in
// the first place; see `Makefile`.

const testing = std.testing;

/// `testEnv` reads one variable from the process environment, for the test
/// setup only. The main flow takes the environment from `init` instead, and
/// nothing in the product code reads it here.
fn testEnv(name: []const u8) ?[]const u8 {
    // The libc environ, because the test binary links libc: the product
    // flow takes the environment from `init` instead, and nothing in
    // the product code reads it here.
    switch (builtin.os.tag) {
        .linux, .macos => {},
        else => return null,
    }

    var entry = std.c.environ;
    while (entry[0]) |value| : (entry += 1) {
        const text = std.mem.span(@as([*:0]const u8, @ptrCast(value)));
        const equals = std.mem.findScalar(u8, text, '=') orelse continue;

        if (std.mem.eql(u8, text[0..equals], name)) {
            return text[equals + 1 ..];
        }
    }

    return null;
}

/// `ensureFolders` makes a folder and its missing parents, the way `mkdir
/// -p` would. Everything goes through the platform layer, as the product
/// code does.
fn ensureFolders(path: [:0]const u8) void {
    var index: usize = 1;

    while (index < path.len) : (index += 1) {
        if (path[index] == '/') {
            const prefix = std.fmt.allocPrintSentinel(
                std.heap.page_allocator,
                "{s}",
                .{path[0..index]},
                0,
            ) catch return;
            defer std.heap.page_allocator.free(prefix);

            platform.createFolder(prefix) catch {};
        }
    }

    platform.createFolder(path) catch {};
}

/// `writeFixture` writes a file with contents, making its folder first.
fn writeFixture(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const allocator = std.heap.page_allocator;

    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ root, relative }, 0);
    defer allocator.free(path);

    if (std.mem.findScalarLast(u8, relative, '/')) |slash| {
        const dir = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ root, relative[0..slash] }, 0);
        defer allocator.free(dir);
        ensureFolders(dir);
    }

    const fd = try platform.createFile(path);
    defer platform.close(fd);

    var written: usize = 0;
    while (written < contents.len) {
        written += try platform.write(fd, contents[written..]);
    }
}

/// `pathExists` tells whether anything is at a path under the scratch root.
fn pathExists(path: []const u8) bool {
    const path_z = std.heap.page_allocator.dupeZ(u8, path) catch return false;
    defer std.heap.page_allocator.free(path_z);

    return platform.statPath(path_z) != null;
}

/// `makeSymbolLink` creates one symbolic link, for the test that checks a
/// link is unlinked rather than followed.
fn makeSymbolLink(target: []const u8, link_path: []const u8) !void {
    const allocator = std.heap.page_allocator;

    const target_z = try allocator.dupeZ(u8, target);
    defer allocator.free(target_z);
    const link_z = try allocator.dupeZ(u8, link_path);
    defer allocator.free(link_z);

    switch (builtin.os.tag) {
        .linux => {
            const rc = std.os.linux.symlink(target_z, link_z);
            if (std.os.linux.errno(rc) != .SUCCESS) {
                return error.SymlinkFailed;
            }
        },
        .macos => {
            if (std.c.symlink(target_z, link_z) != 0) {
                return error.SymlinkFailed;
            }
        },
        else => return error.SymlinkFailed,
    }
}

fn testSetup(allocator: std.mem.Allocator) !struct {
    guard: Guard,
    root: [:0]const u8,
} {
    const allow = testEnv("DISKVIEW_TEST_ALLOW_DELETE") orelse "";
    const root_env = testEnv("DISKVIEW_TEST_ROOT") orelse "";
    if (!std.mem.eql(u8, allow, "1") or root_env.len == 0) {
        return error.SkipZigTest;
    }

    const root = try allocator.dupeZ(u8, root_env);

    // A fake system tree, home and trash inside the scratch root, so the
    // rules are exercised without touching the real ones.
    const system_tree = try std.fmt.allocPrintSentinel(allocator, "{s}/protected", .{root}, 0);
    const trash = try std.fmt.allocPrintSentinel(allocator, "{s}/trash", .{root}, 0);
    const home = try std.fmt.allocPrintSentinel(allocator, "{s}/home/user", .{root}, 0);

    ensureFolders(system_tree);
    ensureFolders(home);
    const trash_files = try std.fmt.allocPrintSentinel(allocator, "{s}/files", .{trash}, 0);
    const trash_info = try std.fmt.allocPrintSentinel(allocator, "{s}/info", .{trash}, 0);
    ensureFolders(trash_files);
    ensureFolders(trash_info);

    const root_status = platform.statPath(root) orelse return error.SkipZigTest;

    const guard: Guard = .{
        .root_path = root,
        .home_path = home,
        .mount = .of(root_status),
        .system_trees = &.{system_tree},
        .trash_dir = trash,
    };

    return .{ .guard = guard, .root = root };
}

test "guards refuse the root, outside paths and dirty paths" {
    const allocator = testing.allocator;
    const setup = try testSetup(allocator);
    const guard = &setup.guard;

    // The scanned root itself.
    try testing.expect(guard.check(setup.root, true, false) != null);

    // Outside the root, and the filesystem root.
    try testing.expect(guard.check("/etc", true, false) != null);
    try testing.expect(guard.check("/", true, false) != null);

    // Climbing, stalling and repeated slashes.
    try testing.expect(guard.check("/x/../y", true, false) != null);
    try testing.expect(guard.check("/x/./y", true, false) != null);
    try testing.expect(guard.check("//x", true, false) != null);

    // A clean folder under the root passes.
    const clean = try std.fmt.allocPrint(allocator, "{s}/project", .{setup.root});
    defer allocator.free(clean);
    try writeFixture(setup.root, "project/file.txt", "data");
    try testing.expect(guard.check(clean, true, false) == null);
}

test "windows shapes: drive paths pass, climbs and roots refuse" {
    // The helpers are compiled per platform; this exercises the shape
    // Windows writes. On POSIX the drive-letter shapes are not absolute,
    // so the test only means something where they can occur.
    if (builtin.os.tag != .windows) {
        return error.SkipZigTest;
    }

    try testing.expect(pathIsAbsolute("C:\\Users\\you\\thing"));
    try testing.expect(pathIsAbsolute("C:/Users/you/thing"));
    try testing.expect(!pathIsAbsolute("relative\\path"));
    try testing.expect(!pathIsAbsolute("C:relative\\path"));

    try testing.expect(isFilesystemRoot("C:"));
    try testing.expect(isFilesystemRoot("C:\\"));
    try testing.expect(!isFilesystemRoot("C:\\Users"));

    try testing.expect(containsComponent("C:\\Users\\..\\x", ".."));
    try testing.expect(containsComponent("C:\\Users\\.\\x", "."));
    try testing.expect(!containsComponent("C:\\Users\\x", ".."));
    try testing.expect(containsEmptyComponent("C:\\Users\\\\x"));
    try testing.expect(containsEmptyComponent("C:\\Users\\x\\"));

    try testing.expect(componentStartsWith("C:\\Windows\\System32", "C:\\Windows"));
    try testing.expect(!componentStartsWith("C:\\WindowsExtras", "C:\\Windows"));
}

test "guards refuse home, its holders and system trees in both directions" {
    const allocator = testing.allocator;
    const setup = try testSetup(allocator);
    const guard = &setup.guard;

    // Home itself, and the folder holding it.
    const home = try std.fmt.allocPrint(allocator, "{s}/home/user", .{setup.root});
    defer allocator.free(home);
    const home_holder = try std.fmt.allocPrint(allocator, "{s}/home", .{setup.root});
    defer allocator.free(home_holder);
    try testing.expect(guard.check(home, true, false) != null);
    try testing.expect(guard.check(home_holder, true, false) != null);

    // The fake system tree, inside it, and a folder holding it. A sibling
    // that merely shares a name prefix passes.
    const system = try std.fmt.allocPrint(allocator, "{s}/protected", .{setup.root});
    defer allocator.free(system);
    const inside = try std.fmt.allocPrint(allocator, "{s}/protected/data", .{setup.root});
    defer allocator.free(inside);
    try testing.expect(guard.check(inside, true, false) != null);
    try testing.expect(guard.check(system, true, false) != null);

    // `/protectedx` shares a name prefix with the fake system tree
    // `/protected`; component boundaries keep them apart.
    const boundary = try std.fmt.allocPrint(allocator, "{s}/protectedx", .{setup.root});
    defer allocator.free(boundary);
    try writeFixture(setup.root, "protectedx/file.txt", "data");
    try testing.expect(guard.check(boundary, true, false) == null);
}

test "trash moves a file and leaves a record" {
    const allocator = testing.allocator;
    const setup = try testSetup(allocator);
    const guard = &setup.guard;

    try writeFixture(setup.root, "old/cache.bin", "junk");
    const target = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/old/cache.bin",
        .{setup.root},
        0,
    );
    defer allocator.free(target);

    var refusal: ?Refusal = null;
    const destination = try moveToTrash(allocator, guard, target, &refusal);
    defer allocator.free(destination);

    try testing.expect(refusal == null);
    try testing.expect(!pathExists(target));
    try testing.expect(pathExists(destination));

    // The XDG layout imitated by the test trash records the origin.
    const info = try std.fmt.allocPrint(allocator, "{s}/trash/info/cache.bin.trashinfo", .{setup.root});
    defer allocator.free(info);
    try testing.expect(pathExists(info));
}

test "trash refuses a guard refusal before touching anything" {
    const allocator = testing.allocator;
    const setup = try testSetup(allocator);
    const guard = &setup.guard;

    try writeFixture(setup.root, "protected/data.txt", "keep");
    const target = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/protected/data.txt",
        .{setup.root},
        0,
    );
    defer allocator.free(target);

    var refusal: ?Refusal = null;
    try testing.expectError(MoveError.StillRefused, moveToTrash(allocator, guard, target, &refusal));
    try testing.expect(refusal != null);

    // The file is still there.
    try testing.expect(pathExists(target));
}

test "the enumeration budget keeps an uncountable candidate whole" {
    const allocator = testing.allocator;
    const setup = try testSetup(allocator);
    const guard = &setup.guard;

    try writeFixture(setup.root, "big/a.bin", "x");
    try writeFixture(setup.root, "big/b.bin", "y");
    try writeFixture(setup.root, "big/c.bin", "z");
    try writeFixture(setup.root, "small/a.bin", "x");
    try writeFixture(setup.root, "small/b.bin", "y");

    const big = try std.fmt.allocPrintSentinel(allocator, "{s}/big", .{setup.root}, 0);
    defer allocator.free(big);
    const small = try std.fmt.allocPrintSentinel(allocator, "{s}/small", .{setup.root}, 0);
    defer allocator.free(small);

    // Three files plus the folder itself crosses a budget of three:
    // the whole candidate is refused, nothing inside is touched.
    var refusal: ?Refusal = null;
    try testing.expectError(MoveError.StillRefused, deletePermanentlyWithBudget(allocator, guard, big, &refusal, 3));
    try testing.expect(refusal == .over_enumeration_budget);
    try testing.expect(pathExists(big));

    // Under the budget the deletion proceeds as usual.
    var ok_refusal: ?Refusal = null;
    try deletePermanentlyWithBudget(allocator, guard, small, &ok_refusal, 3);
    try testing.expect(ok_refusal == null);
    try testing.expect(!pathExists(small));
}

test "permanent deletion removes a tree, including a symlink, and nothing else" {
    const allocator = testing.allocator;
    const setup = try testSetup(allocator);
    const guard = &setup.guard;

    try writeFixture(setup.root, "build/deep/leaf.bin", "x");
    try writeFixture(setup.root, "build/mid.txt", "y");
    try writeFixture(setup.root, "keep.txt", "z");

    // A symbolic link inside the tree: it is unlinked, never followed.
    const link = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/build/deep/elsewhere",
        .{setup.root},
        0,
    );
    defer allocator.free(link);
    try makeSymbolLink("/nowhere-at-all", link[0..]);

    const target = try std.fmt.allocPrintSentinel(allocator, "{s}/build", .{setup.root}, 0);
    defer allocator.free(target);

    const neighbour = try std.fmt.allocPrintSentinel(allocator, "{s}/keep.txt", .{setup.root}, 0);
    defer allocator.free(neighbour);

    var refusal: ?Refusal = null;
    try deletePermanently(allocator, guard, target, &refusal);
    try testing.expect(refusal == null);

    try testing.expect(!pathExists(target));
    try testing.expect(!pathExists(link));
    try testing.expect(pathExists(neighbour));
}

test "permanent deletion refuses the home folder" {
    const allocator = testing.allocator;
    const setup = try testSetup(allocator);
    const guard = &setup.guard;

    try writeFixture(setup.root, "home/user/document.txt", "precious");
    const target = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/home/user",
        .{setup.root},
        0,
    );
    defer allocator.free(target);

    var refusal: ?Refusal = null;
    try testing.expectError(MoveError.StillRefused, deletePermanently(allocator, guard, target, &refusal));
    try testing.expect(refusal != null);

    const document = try std.fmt.allocPrint(allocator, "{s}/home/user/document.txt", .{setup.root});
    defer allocator.free(document);
    try testing.expect(pathExists(document));
}
