//! Linux. diskview calls the kernel directly, without libc, so the release
//! build is one static binary that runs on any Linux of its architecture;
//! `main` explains why it doesn't go through `std.Io` either.
//!
//! A folder is listed with `getdents64`, and each entry is read with a
//! `statx` of its own. `statx` tells mounts apart by their mount IDs, which
//! catches bind mounts, which have the same device as the folder they show.

const std = @import("std");
const linux = std.os.linux;
const Atomic = std.atomic.Value;

pub const path_max = linux.PATH_MAX;

// ── Defaults ──

pub const default_root = "/";

pub const threads_help = "one per logical CPU";

pub const reading_help =
    \\Run it with sudo
    \\to include directories you can't read.
;

pub fn defaultWorkersCount() usize {
    return std.Thread.getCpuCount() catch 4;
}

/// Linux needs no setup before a scan; see the macOS `init`.
pub fn init() void {}

/// The scan thread hooks exist for the platforms that need them; Linux
/// needs nothing before or after a scan thread.
///
/// There was an io_uring reader here: a per-thread ring that read a
/// folder's statuses in batched statx submissions. On a real ring it
/// waited forever for completions that never arrived, and ignored
/// SIGTERM while it did, so the flag that reached it was refused and
/// the code removed rather than left behind a switch that wedges. The
/// design is in the git history (platform/linux.zig before this
/// comment) for whoever understands the hang.
pub fn initScanThread() void {}

pub fn doneScanThread() void {}

// ── Entries ──

/// `Status` is what a scan reads about an entry.
pub const Status = struct {
    is_folder: bool,

    /// The blocks the entry takes on disk, as `du` counts them.
    bytes: u64,

    /// The size `ls -l` shows: what the bytes stand for, holes included.
    size: u64,

    /// The last write under this entry, in Unix seconds, as far back as
    /// 2106 keeps in the tree's u32.
    mtime: u32,

    links_count: u32,
    device: u64,
    inode: u64,
    mount_id: u64,

    fn of(status: linux.Statx) Status {
        return .{
            .is_folder = linux.S.ISDIR(status.mode),
            .bytes = status.blocks * 512,
            .size = status.size,
            .mtime = std.math.lossyCast(u32, status.mtime.sec),
            .links_count = status.nlink,
            .device = @as(u64, status.dev_major) << 32 | status.dev_minor,
            .inode = status.ino,
            .mount_id = status.mnt_id,
        };
    }
};

/// `Mount` is the mount a scan stays on, the root's.
pub const Mount = struct {
    id: u64,
    device: u64,

    pub fn of(root: Status) Mount {
        return .{ .id = root.mount_id, .device = root.device };
    }

    /// `holds` tells whether an entry belongs to the scan. An entry with
    /// something mounted over it has another mount ID: another filesystem,
    /// or a folder or file of this one shown a second time (a bind mount, as
    /// chroot jails use). A bind mount's files count where they really are,
    /// or not at all when that is outside the root.
    ///
    /// A btrfs subvolume can share its parent's mount but has a device of
    /// its own. It stays out, as `du -x` leaves it out: snapshots are
    /// subvolumes too, and would count everything they share again. Before
    /// Linux 5.8, `statx` reports no mount IDs, so they read 0 and only the
    /// device tells mounts apart.
    pub fn holds(mount: Mount, status: Status) bool {
        return status.mount_id == mount.id and status.device == mount.device;
    }
};

/// An entry's `statx` doesn't follow a symbolic link or trigger an
/// automount, and takes a network filesystem's cached attributes.
const entry_flags = linux.AT.SYMLINK_NOFOLLOW |
    linux.AT.NO_AUTOMOUNT |
    linux.AT.STATX_DONT_SYNC;

const status_mask: linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .NLINK = true,
    .INO = true,
    .SIZE = true,
    .BLOCKS = true,
    .MTIME = true,
    .MNT_ID = true,
};

/// `statPath` reads the file at `path`, without following a symbolic link
/// at its end, or returns null when it can't.
pub fn statPath(path: [*:0]const u8) ?Status {
    return statWithFlags(path, linux.AT.SYMLINK_NOFOLLOW);
}

/// `statAsEntry` reads the file at `path` as a listing reads its entries,
/// so it mounts nothing on the way.
pub fn statAsEntry(path: [*:0]const u8) ?Status {
    return statWithFlags(path, entry_flags);
}

fn statWithFlags(path: [*:0]const u8, flags: u32) ?Status {
    var status: linux.Statx = undefined;
    const statx_rc = linux.statx(linux.AT.FDCWD, path, flags, status_mask, &status);
    if (linux.errno(statx_rc) != .SUCCESS) {
        return null;
    }

    return .of(status);
}

// ── Listing Folders ──

pub const OpenedFolder = union(enum) {
    listing: Listing,

    /// The path no longer leads to a folder: it was removed, or replaced by
    /// a file or a symbolic link.
    vanished,

    /// The folder can't be opened: no permission, or another error.
    denied,

    /// The folder leads into another mount. Linux never finds one here:
    /// each entry's `statx` already told mount points apart.
    mount_point,
};

/// `openFolder` opens the folder at `path` for listing into `buffer`.
pub fn openFolder(path: [*:0]const u8, buffer: []align(8) u8, mount: Mount) OpenedFolder {
    _ = mount;

    const flags: linux.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };

    const rc = linux.openat(linux.AT.FDCWD, path, flags, 0);

    return switch (linux.errno(rc)) {
        .SUCCESS => .{ .listing = .{ .fd = @intCast(rc), .buffer = buffer } },
        .NOENT, .NOTDIR, .LOOP => .vanished,
        else => .denied,
    };
}

pub const Entry = struct {
    name: []const u8,

    /// Null when the entry couldn't be read.
    status: ?Status,
};

/// `Listing` reads a folder's entries in batches, as `getdents64` returns
/// them, and each entry's status as it is taken.
pub const Listing = struct {
    fd: i32,
    buffer: []align(8) u8,
    size: usize = 0,
    offset: usize = 0,

    /// `readBatch` reads the next batch of entries, and tells whether there
    /// was one.
    pub fn readBatch(listing: *Listing) bool {
        const read_size = linux.getdents64(listing.fd, listing.buffer.ptr, listing.buffer.len);

        if (linux.errno(read_size) != .SUCCESS or read_size == 0) {
            return false;
        }

        listing.size = read_size;
        listing.offset = 0;

        return true;
    }

    /// `next` returns the batch's next entry, other than "." and "..", or
    /// null after its last. Its name lasts until the next batch is read.
    pub fn next(listing: *Listing) ?Entry {
        while (listing.offset < listing.size) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(
                &listing.buffer[listing.offset],
            );

            const name_offset = listing.offset + @offsetOf(linux.dirent64, "name");
            const name_z: [*:0]const u8 = @ptrCast(&listing.buffer[name_offset]);

            listing.offset += entry.reclen;

            const name = std.mem.span(name_z);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
                continue;
            }

            var status: linux.Statx = undefined;
            const statx_rc = linux.statx(listing.fd, name_z, entry_flags, status_mask, &status);
            if (linux.errno(statx_rc) != .SUCCESS) {
                return .{ .name = name, .status = null };
            }

            return .{ .name = name, .status = .of(status) };
        }

        return null;
    }

    pub fn close(listing: *Listing) void {
        _ = linux.close(listing.fd);
    }
};

// ── Paths And Disks ──

/// `realPath` gives the absolute path of the file at `path`, without `.`,
/// `..` or symbolic links. That is the path /proc/self/fd shows for the
/// file once it is open, which is how musl's `realpath` finds it too.
pub fn realPath(allocator: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    const path_z = try allocator.dupeZ(u8, path);

    const open_rc = linux.openat(linux.AT.FDCWD, path_z, .{ .PATH = true, .CLOEXEC = true }, 0);

    switch (linux.errno(open_rc)) {
        .SUCCESS => {},
        .NOENT, .NOTDIR => return error.FileNotFound,
        .ACCES => return error.AccessDenied,
        else => return error.Unexpected,
    }

    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    var link_buffer: [32]u8 = undefined;
    const link = std.fmt.bufPrintSentinel(&link_buffer, "/proc/self/fd/{d}", .{fd}, 0) catch {
        unreachable;
    };

    var buffer: [linux.PATH_MAX]u8 = undefined;
    const readlink_rc = linux.readlink(link, &buffer, buffer.len);
    if (linux.errno(readlink_rc) != .SUCCESS) {
        return error.ProcUnreadable;
    }

    // A full buffer may hold only the start of the path.
    if (readlink_rc == buffer.len) {
        return error.NameTooLong;
    }

    return allocator.dupeZ(u8, buffer[0..readlink_rc]);
}

pub const DiskSpace = struct {
    total: u64,
    free: u64,
    available: u64,
};

/// `diskSpace` reads the size of the filesystem that holds `path`.
pub fn diskSpace(path: [*:0]const u8) ?DiskSpace {
    var disk: Statfs = undefined;
    const statfs_rc = linux.syscall2(.statfs, @intFromPtr(path), @intFromPtr(&disk));

    if (statfs_rc != 0) {
        return null;
    }

    // Some FUSE and network filesystems report sizes without limits, whose
    // product would overflow; they show as the largest size instead.
    return .{
        .total = disk.blocks *| disk.frsize,
        .free = disk.bfree *| disk.frsize,
        .available = disk.bavail *| disk.frsize,
    };
}

/// Linux's `struct statfs` on 64-bit targets, which `std.os.linux` lacks.
const Statfs = extern struct {
    type: i64,
    bsize: i64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    namelen: i64,
    frsize: u64,
    flags: i64,
    spare: [4]i64,
};

// ── Files ──

pub fn write(fd: i32, bytes: []const u8) error{ Interrupted, WriteFailed }!usize {
    const write_rc = linux.write(fd, bytes.ptr, bytes.len);

    return switch (linux.errno(write_rc)) {
        .SUCCESS => write_rc,
        .INTR => error.Interrupted,
        else => error.WriteFailed,
    };
}

pub fn close(fd: i32) void {
    _ = linux.close(fd);
}

/// `createFile` creates the file `path`, which must not exist yet, for
/// writing. Only its owner can read it.
pub fn createFile(path: [*:0]const u8) error{CreateFailed}!i32 {
    const open_rc = linux.openat(linux.AT.FDCWD, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .CLOEXEC = true,
    }, 0o600);

    if (linux.errno(open_rc) != .SUCCESS) {
        return error.CreateFailed;
    }

    return @intCast(open_rc);
}

/// `openAppend` opens the file at `path` for writing at its end,
/// creating it (mode 0600, owner-only) when missing — the history log's
/// append-only write.
pub fn openAppend(path: [*:0]const u8) error{OpenFailed}!i32 {
    const open_rc = linux.openat(linux.AT.FDCWD, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, 0o600);

    if (linux.errno(open_rc) != .SUCCESS) {
        return error.OpenFailed;
    }

    return @intCast(open_rc);
}

/// `nodeName` is the machine's hostname, from uname's nodename field,
/// into the caller's buffer; null when the kernel won't say.
const TCGETS: u32 = 0x5401;

/// `stdinIsTty` tells whether standard input is a terminal, which is
/// how `rm` decides whether it may ask for confirmation.
pub fn stdinIsTty() bool {
    return linux.ioctl(0, @intCast(TCGETS), 0) == 0;
}

/// `readStdinLine` reads one line from standard input (without the
/// newline) into the caller's buffer; EOF or a full buffer ends it.
pub fn readStdinLine(buffer: []u8) ?[]const u8 {
    var read_total: usize = 0;

    while (read_total < buffer.len) {
        const n = std.posix.read(0, buffer[read_total..]) catch {
            return null;
        };

        if (n == 0) {
            break;
        }

        if (std.mem.indexOfScalar(u8, buffer[read_total .. read_total + n], '\n')) |at| {
            read_total += at;
            break;
        }

        read_total += n;
    }

    return std.mem.trim(u8, buffer[0..read_total], " \t\r");
}

pub fn nodeName(buffer: []u8) ?[]const u8 {
    var uts: linux.utsname = undefined;

    if (linux.errno(linux.uname(&uts)) != .SUCCESS) {
        return null;
    }

    const field: []const u8 = &uts.nodename;
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;

    if (end == 0 or end > buffer.len) {
        return null;
    }

    @memcpy(buffer[0..end], field[0..end]);

    return buffer[0..end];
}

// ── Process Probes ──

/// `ownerRunning` walks /proc, reading every process's comm and exe
/// link, and tells whether any process's name or executable path
/// matches one of the given names. A plain name matches `comm` exactly
/// (so `electron[0-9]*` covers versioned system Electrons via a
/// prefix match on the comm field); a `path:` prefix matches against
/// the executable's full path. Returns null when /proc can't be read
/// at all — the caller treats unknown as busy.
pub fn ownerRunning(allocator: std.mem.Allocator, names: []const []const u8) ?bool {
    _ = allocator;

    var dirent_buf: [4096]u8 align(8) = undefined;
    var name_buf: [256]u8 = undefined;
    var exe_buf: [path_max]u8 = undefined;

    const proc_open_rc = linux.openat(linux.AT.FDCWD, "/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);

    if (linux.errno(proc_open_rc) != .SUCCESS) {
        return null;
    }

    const proc_fd: i32 = @intCast(proc_open_rc);
    defer close(proc_fd);

    // Read /proc entries with getdents64 in batches.
    while (true) {
        const n = linux.getdents64(proc_fd, &dirent_buf, dirent_buf.len);

        if (linux.errno(n) != .SUCCESS or n == 0) {
            break;
        }

        var offset: usize = 0;
        const size: usize = @intCast(n);

        while (offset < size) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&dirent_buf[offset]);

            const name_offset = offset + @offsetOf(linux.dirent64, "name");
            const name_z: [*:0]const u8 = @ptrCast(&dirent_buf[name_offset]);

            offset += entry.reclen;

            const entry_name = std.mem.span(name_z);

            // Only numeric directory names are processes.
            _ = std.fmt.parseInt(u32, entry_name, 10) catch {
                continue;
            };

            const pid_fd = linux.openat(proc_fd, name_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);

            if (linux.errno(pid_fd) != .SUCCESS) {
                continue;
            }

            _ = linux.close(@intCast(pid_fd));

            // comm: the process name without parameters.
            const comm_z = std.fmt.allocPrintSentinel(
                std.heap.page_allocator,
                "/proc/{s}/comm",
                .{entry_name},
                0,
            ) catch continue;
            defer std.heap.page_allocator.free(comm_z);

            if (readSmallFile(comm_z, &name_buf)) |comm_raw| {
                // `comm` ends with a newline; find the content before it.
                const trimmed_end = std.mem.indexOfScalar(u8, comm_raw, '\n') orelse comm_raw.len;
                const trimmed = comm_raw[0..trimmed_end];

                for (names) |name| {
                    if (std.mem.eql(u8, trimmed, name)) {
                        return true;
                    }

                    // Prefix match for `electron[0-9]*` style patterns.
                    if (name.len > 0 and name[name.len - 1] == '*' and
                        std.mem.startsWith(u8, trimmed, name[0 .. name.len - 1]))
                    {
                        return true;
                    }
                }
            }

            // exe: the resolved executable path.
            const exe_z = std.fmt.allocPrintSentinel(
                std.heap.page_allocator,
                "/proc/{s}/exe",
                .{entry_name},
                0,
            ) catch continue;
            defer std.heap.page_allocator.free(exe_z);

            if (readLink(exe_z, &exe_buf)) |exe| {
                for (names) |name| {
                    if (std.mem.startsWith(u8, name, "path:")) {
                        const wanted = name[5..];
                        if (std.mem.eql(u8, exe, wanted) or std.mem.endsWith(u8, exe, wanted)) {
                            return true;
                        }
                    }
                }
            }
        }
    }

    return false;
}

/// `lockHeld` tells whether a lock file is held by any process, by
/// trying to open it with an exclusive flock. A lock that can't be
/// flocked is held; a lock that can, or that doesn't exist, isn't.
pub fn lockHeld(path: [*:0]const u8) bool {
    const open_rc = linux.openat(linux.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
    }, 0);

    if (linux.errno(open_rc) != .SUCCESS) {
        return false; // No file: no lock.
    }

    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    // LOCK_EX | LOCK_NB: grabs the lock or fails immediately.
    const LOCK_EX: u32 = 2;
    const LOCK_NB: u32 = 4;
    const flock = linux.Flock{
        .type = LOCK_EX | LOCK_NB,
        .whence = 0,
        .start = 0,
        .len = 0,
        .pid = 0,
        ._unused = {},
    };

    const rc = linux.fcntl(@intCast(fd), linux.F.SETLK, @intFromPtr(&flock));
    return linux.errno(rc) != .SUCCESS; // Can't grab = held by someone.
}

fn readSmallFile(path: [*:0]const u8, buffer: []u8) ?[]const u8 {
    const open_rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0);

    if (linux.errno(open_rc) != .SUCCESS) {
        return null;
    }

    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    const n = linux.read(fd, buffer.ptr, buffer.len);

    if (linux.errno(n) != .SUCCESS or n == 0) {
        return null;
    }

    return buffer[0..@intCast(n)];
}

pub fn readLink(path: [*:0]const u8, buffer: []u8) ?[]const u8 {
    const n = linux.readlinkat(linux.AT.FDCWD, path, buffer.ptr, buffer.len);

    // readlinkat returns the byte count as usize, or -errno cast to
    // usize on failure (very large value).
    if (n == 0 or n > buffer.len) {
        return null;
    }

    return buffer[0..n];
}
/// exists.
pub fn createFolder(path: [*:0]const u8) error{CreateFolderFailed}!void {
    const mkdir_rc = linux.mkdirat(linux.AT.FDCWD, path, 0o700);

    switch (linux.errno(mkdir_rc)) {
        .SUCCESS, .EXIST => {},
        else => return error.CreateFolderFailed,
    }
}

/// `notifySocket` sends one datagram to a Unix socket at `path` —
/// what sd_notify does with the socket systemd names in
/// $NOTIFY_SOCKET. Tells whether the datagram went.
pub fn notifySocket(path: [*:0]const u8, message: []const u8) bool {
    const path_text = std.mem.span(path);

    if (path_text.len >= 108) {
        return false;
    }

    const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM, 0);
    if (linux.errno(fd_rc) != .SUCCESS) {
        return false;
    }

    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var address: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
    @memset(&address.path, 0);
    @memcpy(address.path[0..path_text.len], path_text);

    const sent = linux.sendto(fd, message.ptr, message.len, 0, @ptrCast(&address), @sizeOf(linux.sockaddr.un));
    return linux.errno(sent) == .SUCCESS;
}

/// `fileIsShared` tells whether a file is writable by group or others
/// — a policy anyone else on the machine could edit. Null when the
/// file can't be read; callers treat that as a warning, never as proof.
pub fn fileIsShared(path: [*:0]const u8) ?bool {
    var status: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path, 0, .{ .MODE = true }, &status);
    if (linux.errno(rc) != .SUCCESS) {
        return null;
    }
    return (status.mode & 0o022) != 0;
}

/// `pidAlive` tells whether a process with the given id exists — the
/// stale-lockfile test: the clean lock names its owner, and a dead
/// owner's lock may be taken over. EPERM means the process exists but
/// belongs to someone else, which counts as alive.
pub fn pidAlive(pid: i32) bool {
    const rc = linux.syscall2(.kill, @intCast(pid), 0); // signal 0: existence probe
    const err = linux.errno(rc);
    return err == .SUCCESS or err == .PERM;
}

/// `removeFile` unlinks the file or symbolic link at `path`, and tells
/// whether that worked. A directory refuses here, as `unlink` does; see
/// `removeFolder`.
pub fn removeFile(path: [*:0]const u8) bool {
    return linux.errno(linux.unlinkat(linux.AT.FDCWD, path, 0)) == .SUCCESS;
}

/// `removeFolder` removes the empty folder at `path`, and tells whether
/// that worked. Only an empty folder goes: the caller walks the tree
/// first, and refuses what it couldn't empty.
pub fn removeFolder(path: [*:0]const u8) bool {
    return linux.errno(linux.unlinkat(linux.AT.FDCWD, path, linux.AT.REMOVEDIR)) == .SUCCESS;
}

pub fn rename(from: [*:0]const u8, to: [*:0]const u8) error{RenameFailed}!void {
    const rename_rc = linux.renameat(linux.AT.FDCWD, from, linux.AT.FDCWD, to);

    if (linux.errno(rename_rc) != .SUCCESS) {
        return error.RenameFailed;
    }
}

/// `mapFile` maps the whole file at `path` into memory, read-only, for
/// `unmapFile` to release.
pub fn mapFile(path: [*:0]const u8) error{ OpenFailed, ReadFailed }![]const u8 {
    const open_rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) {
        return error.OpenFailed;
    }

    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    var status: linux.Statx = undefined;
    const statx_rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &status);

    if (linux.errno(statx_rc) != .SUCCESS or status.size == 0) {
        return error.ReadFailed;
    }

    const map_rc = linux.mmap(null, status.size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(map_rc) != .SUCCESS) {
        return error.ReadFailed;
    }

    const contents: [*]const u8 = @ptrFromInt(map_rc);

    return contents[0..status.size];
}

pub fn unmapFile(contents: []const u8) void {
    _ = linux.munmap(contents.ptr, contents.len);
}

pub fn processId() i32 {
    return linux.getpid();
}

// ── Sockets ──

pub const ListenError = error{ SocketFailed, AddressInUse, AccessDenied, BindFailed, ListenFailed };

/// `listenLocal` opens the server's socket, on 127.0.0.1 at `port`.
pub fn listenLocal(port: u16) ListenError!i32 {
    const socket_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(socket_rc) != .SUCCESS) {
        return error.SocketFailed;
    }

    const socket: i32 = @intCast(socket_rc);
    errdefer _ = linux.close(socket);

    const reuse: u32 = 1;
    _ = linux.setsockopt(
        socket,
        linux.SOL.SOCKET,
        linux.SO.REUSEADDR,
        std.mem.asBytes(&reuse),
        @sizeOf(u32),
    );

    const address: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };

    switch (linux.errno(linux.bind(socket, @ptrCast(&address), @sizeOf(linux.sockaddr.in)))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        .ACCES => return error.AccessDenied,
        else => return error.BindFailed,
    }

    if (linux.errno(linux.listen(socket, 16)) != .SUCCESS) {
        return error.ListenFailed;
    }

    return socket;
}

/// `accept` takes the next connection on `socket`.
pub fn accept(socket: i32) ?i32 {
    const accept_rc = linux.accept4(socket, null, null, linux.SOCK.CLOEXEC);
    if (linux.errno(accept_rc) != .SUCCESS) {
        return null;
    }

    return @intCast(accept_rc);
}

pub const Readiness = enum { readable, writable };

/// `waitFor` waits at most `timeout_ms` until `fd` is ready, and tells
/// whether it is.
pub fn waitFor(fd: i32, readiness: Readiness, timeout_ms: u32) bool {
    const events: i16 = switch (readiness) {
        .readable => linux.POLL.IN,
        .writable => linux.POLL.OUT,
    };

    var ready: [1]linux.pollfd = .{.{ .fd = fd, .events = events, .revents = 0 }};
    const ready_count = linux.poll(&ready, ready.len, @intCast(timeout_ms));

    return linux.errno(ready_count) == .SUCCESS and ready_count == 1;
}

pub fn readv(fd: i32, vectors: []const std.posix.iovec) ?usize {
    const read_rc = linux.readv(fd, vectors.ptr, @intCast(vectors.len));
    if (linux.errno(read_rc) != .SUCCESS) {
        return null;
    }

    return read_rc;
}

/// `send` writes some of `bytes` to a socket. A client that has gone away
/// fails it, without the SIGPIPE a write would raise.
pub fn send(fd: i32, bytes: []const u8) ?usize {
    const send_rc = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
    if (linux.errno(send_rc) != .SUCCESS) {
        return null;
    }

    return send_rc;
}

// ── Threads And Time ──

/// `futexWait` sleeps while `word` holds `expected`, at most `timeout_ns`
/// when given. A signal can end it early.
pub fn futexWait(word: *const Atomic(u32), expected: u32, timeout_ns: ?u64) void {
    var timeout: linux.timespec = undefined;
    const timeout_pointer: ?*const linux.timespec = if (timeout_ns) |duration_ns| pointer: {
        timeout = .{
            .sec = @intCast(duration_ns / std.time.ns_per_s),
            .nsec = @intCast(duration_ns % std.time.ns_per_s),
        };

        break :pointer &timeout;
    } else null;

    const wait_op: linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
    _ = linux.futex_4arg(&word.raw, wait_op, expected, timeout_pointer);
}

/// `futexWakeAll` wakes every thread sleeping on `word`. It makes only the
/// one system call, so a signal handler can call it.
pub fn futexWakeAll(word: *const Atomic(u32)) void {
    const wake_op: linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
    _ = linux.futex_3arg(&word.raw, wake_op, std.math.maxInt(i32));
}

/// `exit` ends the process at once, from any thread or a signal handler.
pub fn exit(status: u8) noreturn {
    linux.exit_group(status);
}

pub const Clock = enum { monotonic, realtime };

/// `readClockNs` reads one of the clocks every Linux has, which can't fail,
/// in nanoseconds.
pub fn readClockNs(clock: Clock) u64 {
    var time: linux.timespec = undefined;
    _ = linux.clock_gettime(switch (clock) {
        .monotonic => .MONOTONIC,
        .realtime => .REALTIME,
    }, &time);

    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}
