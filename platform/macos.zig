//! macOS. diskview calls libSystem here, which Zig links for every macOS
//! target: Apple keeps the system calls themselves private, and changes
//! them between releases.
//!
//! A folder is listed with `getattrlistbulk`, which fills a buffer with a
//! record for each of hundreds of entries, holding the attributes diskview
//! asks for, where Linux takes a `statx` per entry. The record layout
//! follows <sys/attr.h> and zlob's walker (src/walker/scan_darwin.zig in
//! github.com/dmtrKovalenko/zlob), which fff uses; diskview asks for the
//! space an entry takes on disk rather than its length.
//!
//! macOS has no bind mounts, so a mount is its device. A listing can find a
//! mount point two ways: the folder's record says something is mounted on
//! it, or the folder, once opened, is on another device; see `openFolder`.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const Atomic = std.atomic.Value;

pub const path_max = c.PATH_MAX;

// ── Defaults ──

/// The volume with everything that isn't macOS itself. Since macOS 10.15,
/// `/` is a sealed, read-only system volume, and folders such as /Users
/// and /Applications lead into this one, which is mounted below it. A scan
/// of `/` stays on the system volume and would show little else.
pub const default_root = "/System/Volumes/Data";

pub const threads_help = "one per logical CPU, at most 6";

pub const reading_help =
    \\Run it with sudo
    \\to include directories you can't read. macOS keeps some, such as
    \\~/Library/Mail, even from sudo until your terminal has Full Disk Access.
;

/// APFS lists folders under kernel locks the whole system shares, so past a
/// few threads, more only wait on each other. zlob measured a warm walk on
/// an M4 Max (12 performance and 4 efficiency cores): 180 ms with 6
/// threads, 245 ms with 8, 470 ms with 12 and 540 ms with 16, as slow as
/// one.
const workers_count_max = 6;

pub fn defaultWorkersCount() usize {
    return @min(std.Thread.getCpuCount() catch 4, workers_count_max);
}

/// `init` keeps the scan from downloading files that are only in iCloud or
/// another file provider. Listing such a "dataless" folder would download
/// its entries; this way the listing fails, and the folder shows as one the
/// scan couldn't read.
pub fn init() void {
    _ = setiopolicy_np(
        iopol_type_vfs_materialize_dataless_files,
        iopol_scope_process,
        iopol_materialize_dataless_files_off,
    );
}

/// Whether scan threads should build an io_uring ring at all. Only the
/// Linux platform implements rings; the flag is declared here so `main`
/// can set it unconditionally on every platform.
pub var ring_requested: bool = false;

/// `initScanThread` asks for the scheduling class of work someone waits
/// for, which runs on performance cores rather than efficiency cores.
pub fn initScanThread() void {}

/// Windows and Linux free a scan thread's ring here; macOS keeps nothing
/// of the kind.
pub fn doneScanThread() void {
    _ = c.pthread_set_qos_class_self_np(.USER_INITIATED, 0);
}

// ── Entries ──

/// `Status` is what a scan reads about an entry.
pub const Status = struct {
    is_folder: bool,

    /// The space the entry takes on disk, all its forks, as `du` counts it.
    bytes: u64,

    /// The size `ls -l` shows: the data fork's length, without the space
    /// tail blocks and sparse holes stand for.
    size: u64,

    /// The last write under this entry, in Unix seconds, as far back as
    /// 2106 keeps in the tree's u32.
    mtime: u32,

    links_count: u32,
    device: u64,
    inode: u64,

    /// Another filesystem is mounted on the folder, or would be once it is
    /// opened: an autofs trigger, such as /System/Volumes/Data/home.
    is_mount_point: bool,
};

/// `Mount` is the mount a scan stays on, the root's.
pub const Mount = struct {
    device: u64,
    root_inode: u64,

    pub fn of(root: Status) Mount {
        return .{ .device = root.device, .root_inode = root.inode };
    }

    /// `holds` tells whether an entry belongs to the scan.
    pub fn holds(mount: Mount, status: Status) bool {
        return status.device == mount.device and !status.is_mount_point;
    }

    /// `holdsOpened` tells whether an opened folder belongs to the scan. A
    /// mount point opens into the root of what is mounted there, which says
    /// it is a mount point, as the scan's own root may.
    fn holdsOpened(mount: Mount, folder: Status) bool {
        return folder.device == mount.device and
            (!folder.is_mount_point or folder.inode == mount.root_inode);
    }
};

/// `statPath` reads the file at `path`, without following a symbolic link
/// at its end, or returns null when it can't.
pub fn statPath(path: [*:0]const u8) ?Status {
    var record: RecordBuffer = undefined;
    if (getattrlist(path, &attributes, &record, record.len, fsopt_nofollow) != 0) {
        return null;
    }

    return parseSingleRecord(&record);
}

/// macOS has no flag that keeps a lookup from triggering an automount, as
/// Linux's `AT_NO_AUTOMOUNT` does, so this reads the path as `statPath`.
pub const statAsEntry = statPath;

// ── Listing Folders ──

pub const OpenedFolder = union(enum) {
    listing: Listing,

    /// The path no longer leads to a folder: it was removed, or replaced by
    /// a file or a symbolic link.
    vanished,

    /// The folder can't be opened: no permission, or another error.
    denied,

    /// The folder opened into another mount.
    mount_point,
};

/// `openFolder` opens the folder at `path` for listing into `buffer`. The
/// folder's record in its parent's listing should have said whether it is a
/// mount point, but the attributes a filesystem fills in for
/// `getattrlistbulk` are up to it, so the opened folder is checked too.
pub fn openFolder(path: [*:0]const u8, buffer: []align(8) u8, mount: Mount) OpenedFolder {
    const fd = c.openat(c.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    });

    if (fd < 0) {
        return switch (lastError()) {
            .NOENT, .NOTDIR, .LOOP => .vanished,
            else => .denied,
        };
    }

    var record: RecordBuffer = undefined;
    const folder = if (fgetattrlist(fd, &attributes, &record, record.len, 0) == 0)
        parseSingleRecord(&record)
    else
        null;

    const folder_status = folder orelse {
        close(fd);

        return .denied;
    };

    if (!mount.holdsOpened(folder_status)) {
        close(fd);

        return .mount_point;
    }

    var listing: Listing = .{
        .fd = fd,
        .buffer = buffer,
        .device = folder_status.device,
        .step = .first_batch,
    };

    // The first batch tells whether the folder can be listed in bulk, and
    // whether it can be listed at all: a protected folder, or one that is
    // only in iCloud, may open and then fail to list.
    switch (listing.readBulk()) {
        .batch => {},
        .end => listing.step = .done,

        .failed => {
            close(fd);

            return .denied;
        },

        .unsupported => {
            listing.names = openNames(fd) orelse {
                close(fd);

                return .denied;
            };
            listing.step = .names;
        },
    }

    return .{ .listing = listing };
}

/// `openNames` opens a folder's entries for `readdir`, on a copy of its
/// descriptor, which `closedir` closes.
fn openNames(fd: c.fd_t) ?*c.DIR {
    const names_fd = c.dup(fd);
    if (names_fd < 0) {
        return null;
    }

    return c.fdopendir(names_fd) orelse {
        close(names_fd);

        return null;
    };
}

pub const Entry = struct {
    name: []const u8,

    /// Null when the entry couldn't be read.
    status: ?Status,
};

/// `Listing` reads a folder's entries in batches, as `getattrlistbulk`
/// returns them. On a filesystem without it, it reads the names with
/// `readdir`, and each entry with a `getattrlistat` of its own.
pub const Listing = struct {
    fd: c.fd_t,
    buffer: []align(8) u8,

    /// The folder's own device, for a record that doesn't give one.
    device: u64,

    step: Step,

    /// The records left in the batch, and where the next one starts.
    records_count: u32 = 0,
    offset: usize = 0,

    names: ?*c.DIR = null,

    const Step = enum {
        /// `openFolder` read the first batch; `readBatch` returns it.
        first_batch,
        bulk,
        names,
        done,
    };

    /// A batch of names stands for this many entries, so an exit can stop
    /// a long listing between batches, as it does in bulk.
    const names_batch_count = 1024;

    /// `readBatch` reads the next batch of entries, and tells whether there
    /// was one.
    pub fn readBatch(listing: *Listing) bool {
        switch (listing.step) {
            .first_batch => {
                listing.step = .bulk;

                return true;
            },

            .bulk => {
                if (listing.readBulk() == .batch) {
                    return true;
                }

                listing.step = .done;

                return false;
            },

            .names => {
                listing.records_count = names_batch_count;

                return true;
            },

            .done => return false,
        }
    }

    /// After the first batch, a listing that fails ends, as on Linux.
    const BulkRead = enum { batch, end, unsupported, failed };

    fn readBulk(listing: *Listing) BulkRead {
        while (true) {
            const count = getattrlistbulk(
                listing.fd,
                &bulk_attributes,
                listing.buffer.ptr,
                listing.buffer.len,
                fsopt_nofollow,
            );

            if (count > 0) {
                listing.records_count = @intCast(count);
                listing.offset = 0;

                return .batch;
            }

            if (count == 0) {
                return .end;
            }

            switch (lastError()) {
                .INTR => continue,
                // `ENOTSUP`, which has the same number.
                .INVAL, .OPNOTSUPP => return .unsupported,
                else => return .failed,
            }
        }
    }

    /// `next` returns the batch's next entry, or null after its last. Its
    /// name lasts until the next batch is read.
    pub fn next(listing: *Listing) ?Entry {
        if (listing.names != null) {
            return listing.nextByName();
        }

        while (listing.records_count > 0) {
            listing.records_count -= 1;

            const rest = listing.buffer[listing.offset..];
            const length: usize = if (rest.len >= 4) readInt(u32, rest[0..4]) else 0;

            // A record that doesn't fit would be the kernel's mistake; it
            // ends the batch.
            if (length < 4 or length > rest.len) {
                listing.records_count = 0;

                break;
            }

            listing.offset += length;

            return parseRecord(rest[0..length], listing.device) catch .{
                .name = "",
                .status = null,
            };
        }

        return null;
    }

    fn nextByName(listing: *Listing) ?Entry {
        const names = listing.names orelse {
            return null;
        };

        while (listing.records_count > 0) {
            const entry = c.readdir(names) orelse {
                listing.records_count = 0;
                listing.step = .done;

                return null;
            };

            const name_z: [*:0]const u8 = @ptrCast(&entry.name);
            const name = name_z[0..entry.namlen];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
                continue;
            }

            listing.records_count -= 1;

            var record: RecordBuffer = undefined;
            const status = if (getattrlistat(
                listing.fd,
                name_z,
                &attributes,
                &record,
                record.len,
                fsopt_nofollow,
            ) == 0) parseSingleRecord(&record) else null;

            return .{ .name = name, .status = status };
        }

        return null;
    }

    pub fn close(listing: *Listing) void {
        if (listing.names) |names| {
            _ = c.closedir(names);
        }

        _ = c.close(listing.fd);
    }
};

// ── Attribute Records ──
//
// `getattrlist` writes one record, and `getattrlistbulk` one for each entry:
// its length, the attributes it holds, and then those attributes, the
// common ones first, then a folder's or a file's, each group in the order
// of the attributes' bits. `ATTR_CMN_ERROR` is the exception: it comes
// right after the attributes it holds. Values are aligned to 4 bytes only.
// A name is a reference to bytes after the values, counted from the
// reference itself, with the closing 0.

const AttrList = extern struct {
    bitmapcount: u16 = attr_bit_map_count,
    reserved: u16 = 0,
    commonattr: u32,
    volattr: u32 = 0,
    dirattr: u32,
    fileattr: u32,
    forkattr: u32 = 0,
};

/// The attributes diskview reads. A record says which of them it holds.
const attributes: AttrList = .{
    .commonattr = attr_cmn_returned_attrs |
        attr_cmn_name |
        attr_cmn_devid |
        attr_cmn_objtype |
        attr_cmn_modtime |
        attr_cmn_fileid,
    .dirattr = attr_dir_mountstatus | attr_dir_allocsize,
    .fileattr = attr_file_linkcount | attr_file_allocsize | attr_file_datalength,
};

/// A listing also asks for the error of each entry, so one it can't read
/// comes with its error rather than failing the whole batch.
const bulk_attributes: AttrList = list: {
    var list = attributes;
    list.commonattr |= attr_cmn_error;

    break :list list;
};

/// One record: its length, the attributes it holds, the values, and a name
/// of at most 255 UTF-16 code units, up to 765 bytes in UTF-8.
const RecordBuffer = [2048]u8;

/// `parseSingleRecord` reads the one record `getattrlist` wrote.
fn parseSingleRecord(record: *const RecordBuffer) ?Status {
    const length = readInt(u32, record[0..4]);
    if (length > record.len) {
        return null;
    }

    const entry = parseRecord(record[0..length], 0) catch {
        return null;
    };

    return entry.status;
}

/// `parseRecord` reads one record. `device` stands in for a device the
/// record doesn't give.
fn parseRecord(bytes: []const u8, device: u64) error{Truncated}!Entry {
    var record: Record = .{ .bytes = bytes };

    _ = try record.take(u32);
    const common = try record.take(u32);
    _ = try record.take(u32);
    const folder_attributes = try record.take(u32);
    const file_attributes = try record.take(u32);
    _ = try record.take(u32);

    if (common & attr_cmn_error != 0) {
        if (try record.take(u32) != 0) {
            return .{ .name = "", .status = null };
        }
    }

    var name: []const u8 = "";

    if (common & attr_cmn_name != 0) {
        const reference_offset = record.offset;
        const data_offset = try record.take(i32);
        const data_length = try record.take(u32);

        const start = @as(i64, @intCast(reference_offset)) + data_offset;
        if (start < 0 or data_length == 0 or start + data_length > bytes.len) {
            return error.Truncated;
        }

        name = bytes[@intCast(start)..][0 .. data_length - 1];
    }

    var status: Status = .{
        .is_folder = false,
        .bytes = 0,
        .size = 0,
        .mtime = 0,
        .links_count = 1,
        .device = device,
        .inode = 0,
        .is_mount_point = false,
    };

    if (common & attr_cmn_devid != 0) {
        status.device = @as(u32, @bitCast(try record.take(i32)));
    }

    if (common & attr_cmn_objtype != 0) {
        status.is_folder = try record.take(u32) == vdir;
    }

    // A modification time is a `struct timespec` in the packed record:
    // seconds and nanoseconds, each a full 8-byte word on this platform,
    // however small the values. The seconds carry the age the page shows;
    // the nanoseconds only make one same-second write newer than another,
    // which no colour in the map can tell apart.
    if (common & attr_cmn_modtime != 0) {
        const seconds = try record.take(i64);
        _ = try record.take(i64);
        status.mtime = std.math.lossyCast(u32, seconds);
    }

    const has_inode = common & attr_cmn_fileid != 0;

    if (has_inode) {
        status.inode = try record.take(u64);
    }

    if (folder_attributes & attr_dir_mountstatus != 0) {
        const mount_status = try record.take(u32);
        status.is_mount_point = mount_status & (dir_mntstatus_mntpoint | dir_mntstatus_trigger) != 0;
    }

    if (folder_attributes & attr_dir_allocsize != 0) {
        status.bytes = try record.take(u64);
    }

    // Without an inode number, the scan couldn't tell this file's other
    // names apart from other files, so it counts as having one.
    if (file_attributes & attr_file_linkcount != 0) {
        const links_count = try record.take(u32);

        if (has_inode) {
            status.links_count = links_count;
        }
    }

    if (file_attributes & attr_file_allocsize != 0) {
        status.bytes = try record.take(u64);
    }

    if (file_attributes & attr_file_datalength != 0) {
        status.size = try record.take(u64);
    }

    // No entry has an empty name; the scan gives that to its small-files
    // nodes.
    if (name.len == 0 and common & attr_cmn_name != 0) {
        return .{ .name = "", .status = null };
    }

    return .{ .name = name, .status = status };
}

const Record = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn take(record: *Record, comptime T: type) error{Truncated}!T {
        if (record.bytes.len - record.offset < @sizeOf(T)) {
            return error.Truncated;
        }

        const value = readInt(T, record.bytes[record.offset..][0..@sizeOf(T)]);
        record.offset += @sizeOf(T);

        return value;
    }
};

fn readInt(comptime T: type, bytes: *const [@sizeOf(T)]u8) T {
    return std.mem.readInt(T, bytes, builtin.cpu.arch.endian());
}

// <sys/attr.h>

const attr_bit_map_count = 5;

const attr_cmn_name = 0x00000001;
const attr_cmn_devid = 0x00000002;
const attr_cmn_objtype = 0x00000008;
const attr_cmn_modtime = 0x00000400;
const attr_cmn_fileid = 0x02000000;
const attr_cmn_error = 0x20000000;
const attr_cmn_returned_attrs = 0x80000000;

const attr_dir_mountstatus = 0x00000004;
const attr_dir_allocsize = 0x00000008;

const dir_mntstatus_mntpoint = 0x00000001;
const dir_mntstatus_trigger = 0x00000002;

const attr_file_linkcount = 0x00000001;
const attr_file_allocsize = 0x00000004;
const attr_file_datalength = 0x00000200;

const fsopt_nofollow = 0x00000001;

// <sys/vnode.h>, `enum vtype`

const vdir = 2;

extern "c" fn getattrlist(
    path: [*:0]const u8,
    attr_list: *const AttrList,
    attr_buf: *anyopaque,
    attr_buf_size: usize,
    options: c_uint,
) c_int;

extern "c" fn fgetattrlist(
    fd: c.fd_t,
    attr_list: *const AttrList,
    attr_buf: *anyopaque,
    attr_buf_size: usize,
    options: c_uint,
) c_int;

extern "c" fn getattrlistat(
    fd: c.fd_t,
    path: [*:0]const u8,
    attr_list: *const AttrList,
    attr_buf: *anyopaque,
    attr_buf_size: usize,
    options: c_ulong,
) c_int;

extern "c" fn getattrlistbulk(
    fd: c.fd_t,
    attr_list: *const AttrList,
    attr_buf: *anyopaque,
    attr_buf_size: usize,
    options: u64,
) c_int;

// <sys/resource.h>

const iopol_type_vfs_materialize_dataless_files = 3;
const iopol_scope_process = 0;
const iopol_materialize_dataless_files_off = 1;

extern "c" fn setiopolicy_np(iotype: c_int, scope: c_int, policy: c_int) c_int;

// ── Paths And Disks ──

/// `realPath` gives the absolute path of the file at `path`, without `.`,
/// `..` or symbolic links.
pub fn realPath(allocator: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    const path_z = try allocator.dupeZ(u8, path);

    var buffer: [path_max]u8 = undefined;
    const resolved = c.realpath(path_z, &buffer) orelse {
        return switch (lastError()) {
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES => error.AccessDenied,
            .NAMETOOLONG => error.NameTooLong,
            else => error.Unexpected,
        };
    };

    return allocator.dupeZ(u8, std.mem.span(resolved));
}

pub const DiskSpace = struct {
    total: u64,
    free: u64,
    available: u64,
};

/// `diskSpace` reads the size of the filesystem that holds `path`. APFS
/// volumes share their container's space, so each reports the container's
/// size and free space.
pub fn diskSpace(path: [*:0]const u8) ?DiskSpace {
    var disk: Statfs = undefined;
    if (statfs(path, &disk) != 0) {
        return null;
    }

    return .{
        .total = disk.blocks *| disk.bsize,
        .free = disk.bfree *| disk.bsize,
        .available = disk.bavail *| disk.bsize,
    };
}

/// macOS's `struct statfs` with 64-bit inode numbers, which every Mac that
/// runs diskview uses.
const Statfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    fssubtype: u32,
    fstypename: [16]u8,
    mntonname: [1024]u8,
    mntfromname: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
};

/// On x86-64, the call that fills that `struct statfs` has its own name, as
/// `fstat`'s does in the standard library.
const statfs = switch (builtin.cpu.arch) {
    .x86_64 => @extern(*const fn ([*:0]const u8, *Statfs) callconv(.c) c_int, .{
        .name = "statfs$INODE64",
    }),
    else => @extern(*const fn ([*:0]const u8, *Statfs) callconv(.c) c_int, .{
        .name = "statfs",
    }),
};

// ── Files ──

pub fn write(fd: i32, bytes: []const u8) error{ Interrupted, WriteFailed }!usize {
    const written = c.write(fd, bytes.ptr, bytes.len);
    if (written >= 0) {
        return @intCast(written);
    }

    return switch (lastError()) {
        .INTR => error.Interrupted,
        else => error.WriteFailed,
    };
}

pub fn close(fd: i32) void {
    _ = c.close(fd);
}

/// `createFile` creates the file `path`, which must not exist yet, for
/// writing. Only its owner can read it.
pub fn createFile(path: [*:0]const u8) error{CreateFailed}!i32 {
    const fd = c.openat(c.AT.FDCWD, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .CLOEXEC = true,
    }, @as(c_uint, 0o600));

    if (fd < 0) {
        return error.CreateFailed;
    }

    return fd;
}

/// `openAppend` opens the file at `path` for writing at its end,
/// creating it (mode 0600, owner-only) when missing — the history log's
/// append-only write.
pub fn openAppend(path: [*:0]const u8) error{OpenFailed}!i32 {
    const fd = c.openat(c.AT.FDCWD, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, @as(c_uint, 0o600));

    if (fd < 0) {
        return error.OpenFailed;
    }

    return fd;
}

extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, nbyte: c_ulong) c_long;

/// `stdinIsTty` tells whether standard input is a terminal.
pub fn stdinIsTty() bool {
    return isatty(0) != 0;
}

/// `readStdinLine` reads one line from standard input (without the
/// newline) into the caller's buffer; EOF or a full buffer ends it.
pub fn readStdinLine(buffer: []u8) ?[]const u8 {
    var read_total: usize = 0;

    while (read_total < buffer.len) {
        const n = read(0, buffer[read_total..].ptr, buffer.len - read_total);

        if (n <= 0) {
            break;
        }

        const count: usize = @intCast(n);

        if (std.mem.indexOfScalar(u8, buffer[read_total .. read_total + count], '\n')) |at| {
            read_total += at;
            break;
        }

        read_total += count;
    }

    return std.mem.trim(u8, buffer[0..read_total], " \t\r");
}

extern "c" fn proc_listpids(kind: u32, typeinfo: u32, buffer: ?*anyopaque, buffersize: c_int) c_int;
extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, buffersize: u32) c_int;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;

const proc_list_all: u32 = 1;
const lock_ex: c_int = 2;
const lock_nb: c_int = 4;

/// `ownerRunning` walks the process list via `proc_listpids`, reading
/// each process's executable path with `proc_pidpath`, and tells
/// whether any process matches one of the given names. A plain name
/// matches the executable's file-name component; a `path:` prefix
/// matches the full path. Returns null when the process list can't be
/// read — the caller treats unknown as busy.
pub fn ownerRunning(allocator: std.mem.Allocator, names: []const []const u8) ?bool {
    _ = allocator;

    const list_bytes = proc_listpids(proc_list_all, 0, null, 0);

    if (list_bytes <= 0) {
        return null;
    }

    const pid_size = @sizeOf(c_int);
    const count: usize = @as(usize, @intCast(list_bytes)) / pid_size;

    const pids = std.heap.page_allocator.alloc(c_int, count) catch {
        return null;
    };
    defer std.heap.page_allocator.free(pids);

    const written = proc_listpids(proc_list_all, 0, pids.ptr, @intCast(count * pid_size));

    if (written <= 0) {
        return null;
    }

    const actual: usize = @as(usize, @intCast(written)) / pid_size;
    var path_buf: [4096]u8 = undefined;

    for (pids[0..actual]) |pid| {
        if (pid == 0) {
            continue;
        }

        const path_len = proc_pidpath(pid, &path_buf, path_buf.len);

        if (path_len <= 0) {
            continue;
        }

        const exe = path_buf[0..@as(usize, @intCast(path_len))];
        const leaf_start = if (std.mem.lastIndexOfScalar(u8, exe, '/')) |slash| slash + 1 else 0;
        const leaf = exe[leaf_start..];

        for (names) |name| {
            if (std.mem.startsWith(u8, name, "path:")) {
                const wanted = name[5..];
                if (std.mem.eql(u8, exe, wanted) or std.mem.endsWith(u8, exe, wanted)) {
                    return true;
                }
            } else if (std.mem.eql(u8, leaf, name)) {
                return true;
            }
        }
    }

    return false;
}

/// `lockHeld` tells whether a lock file is held by any process, by
/// trying to flock it exclusively.
pub fn lockHeld(path: [*:0]const u8) bool {
    const fd = c.open(path, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));

    if (fd < 0) {
        return false;
    }

    defer _ = c.close(fd);

    return c.flock(fd, lock_ex | lock_nb) != 0;
}

extern "c" fn gethostname(name: [*]u8, namelen: c_int) c_int;

/// `nodeName` is the machine's hostname into the caller's buffer; null
/// when the system won't say.
pub fn nodeName(buffer: []u8) ?[]const u8 {
    if (gethostname(buffer.ptr, @intCast(buffer.len)) != 0) {
        return null;
    }

    const end = std.mem.indexOfScalar(u8, buffer[0..buffer.len], 0) orelse buffer.len;

    if (end == 0) {
        return null;
    }

    return buffer[0..end];
}

/// `createFolder` creates the folder `path` for its owner alone, unless it
/// exists.
pub fn createFolder(path: [*:0]const u8) error{CreateFolderFailed}!void {
    if (c.mkdirat(c.AT.FDCWD, path, 0o700) == 0) {
        return;
    }

    switch (lastError()) {
        .EXIST => {},
        else => return error.CreateFolderFailed,
    }
}

/// `notifySocket` sends one datagram to a Unix socket at `path`, the
/// sd_notify call. Tells whether the datagram went.
const sock_dgram: c_int = 2;

pub fn notifySocket(path: [*:0]const u8, message: []const u8) bool {
    const path_text = std.mem.span(path);
    const fd = c.socket(c.AF.UNIX, sock_dgram, 0);
    if (fd < 0) {
        return false;
    }
    defer _ = c.close(fd);

    var address: c.sockaddr.un = std.mem.zeroes(c.sockaddr.un);
    address.family = c.AF.UNIX;
    const length = @min(path_text.len, address.path.len - 1);
    @memcpy(address.path[0..length], path_text[0..length]);

    const sent = c.sendto(fd, message.ptr, message.len, 0, @ptrCast(&address), @sizeOf(c.sockaddr.un));
    return sent >= 0;
}

/// `fileIsShared` tells whether a file is writable by group or others
/// — a policy anyone else on the machine could edit. Null when the
/// file can't be read.
const system_stat: *const fn ([*:0]const u8, *c.Stat) callconv(.c) c_int =
    @extern(*const fn ([*:0]const u8, *c.Stat) callconv(.c) c_int, .{ .name = "stat" });

pub fn fileIsShared(path: [*:0]const u8) ?bool {
    var status: c.Stat = undefined;
    if (system_stat(path, &status) != 0) {
        return null;
    }
    return (status.mode & 0o022) != 0;
}

/// `pidAlive` tells whether a process with the given id exists — the
/// stale-lockfile test: the clean lock names its owner, and a dead
/// owner's lock may be taken over. EPERM means the process exists but
/// belongs to someone else, which counts as alive.
extern "c" fn kill(pid: c_int, sig: c_int) c_int;

pub fn pidAlive(pid: i32) bool {
    if (kill(pid, 0) == 0) return true;
    return lastError() == .PERM;
}

/// `readLink` reads a symbolic link's target. Null when the path isn't
/// a link — the Chromium lock probe asks, and ordinary files answer.
pub fn readLink(path: [*:0]const u8, buffer: []u8) ?[]const u8 {
    const n = c.readlink(path, buffer.ptr, buffer.len);
    if (n <= 0 or n > buffer.len) {
        return null;
    }
    return buffer[0..@intCast(n)];
}

/// `removeFile` unlinks the file or symbolic link at `path`, and tells
/// whether that worked. A directory refuses here, as `unlink` does; see
/// `removeFolder`.
pub fn removeFile(path: [*:0]const u8) bool {
    return c.unlinkat(c.AT.FDCWD, path, 0) == 0;
}

/// `removeFolder` removes the empty folder at `path`, and tells whether
/// that worked. Only an empty folder goes: the caller walks the tree
/// first, and refuses what it couldn't empty.
pub fn removeFolder(path: [*:0]const u8) bool {
    return c.unlinkat(c.AT.FDCWD, path, c.AT.REMOVEDIR) == 0;
}

pub fn rename(from: [*:0]const u8, to: [*:0]const u8) error{RenameFailed}!void {
    if (c.renameat(c.AT.FDCWD, from, c.AT.FDCWD, to) != 0) {
        return error.RenameFailed;
    }
}

/// `mapFile` maps the whole file at `path` into memory, read-only, for
/// `unmapFile` to release.
pub fn mapFile(path: [*:0]const u8) error{ OpenFailed, ReadFailed }![]const u8 {
    const fd = c.openat(c.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) {
        return error.OpenFailed;
    }

    defer close(fd);

    var status: c.Stat = undefined;
    if (c.fstat(fd, &status) != 0 or status.size <= 0) {
        return error.ReadFailed;
    }

    const size: usize = @intCast(status.size);
    const mapped = c.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (mapped == c.MAP_FAILED) {
        return error.ReadFailed;
    }

    const contents: [*]const u8 = @ptrCast(mapped);

    return contents[0..size];
}

pub fn unmapFile(contents: []const u8) void {
    _ = c.munmap(@ptrCast(@alignCast(contents.ptr)), contents.len);
}

pub fn processId() i32 {
    return c.getpid();
}

// ── Sockets ──

pub const ListenError = error{ SocketFailed, AddressInUse, AccessDenied, BindFailed, ListenFailed };

/// `listenLocal` opens the server's socket, on 127.0.0.1 at `port`.
pub fn listenLocal(port: u16) ListenError!i32 {
    const socket = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (socket < 0) {
        return error.SocketFailed;
    }

    errdefer close(socket);

    // macOS has no SOCK_CLOEXEC.
    if (!setCloseOnExec(socket)) {
        return error.SocketFailed;
    }

    const reuse: c_int = 1;
    _ = c.setsockopt(socket, c.SOL.SOCKET, c.SO.REUSEADDR, &reuse, @sizeOf(c_int));

    const address: c.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };

    if (c.bind(socket, @ptrCast(&address), @sizeOf(c.sockaddr.in)) != 0) {
        return switch (lastError()) {
            .ADDRINUSE => error.AddressInUse,
            .ACCES => error.AccessDenied,
            else => error.BindFailed,
        };
    }

    if (c.listen(socket, 16) != 0) {
        return error.ListenFailed;
    }

    return socket;
}

/// `accept` takes the next connection on `socket`. A client that has gone
/// away then fails a send rather than raising SIGPIPE, which Linux asks
/// for on each send instead.
pub fn accept(socket: i32) ?i32 {
    const fd = c.accept(socket, null, null);
    if (fd < 0) {
        return null;
    }

    if (!setCloseOnExec(fd) or c.fcntl(fd, c.F.SETNOSIGPIPE, @as(c_int, 1)) != 0) {
        close(fd);

        return null;
    }

    return fd;
}

fn setCloseOnExec(fd: i32) bool {
    return c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) == 0;
}

pub const Readiness = enum { readable, writable };

/// `waitFor` waits at most `timeout_ms` until `fd` is ready, and tells
/// whether it is.
pub fn waitFor(fd: i32, readiness: Readiness, timeout_ms: u32) bool {
    const events: i16 = switch (readiness) {
        .readable => c.POLL.IN,
        .writable => c.POLL.OUT,
    };

    var ready: [1]c.pollfd = .{.{ .fd = fd, .events = events, .revents = 0 }};

    return c.poll(&ready, ready.len, @intCast(timeout_ms)) == 1;
}

pub fn readv(fd: i32, vectors: []const std.posix.iovec) ?usize {
    const read_size = c.readv(fd, vectors.ptr, @intCast(vectors.len));
    if (read_size < 0) {
        return null;
    }

    return @intCast(read_size);
}

/// `send` writes some of `bytes` to a socket from `accept`.
pub fn send(fd: i32, bytes: []const u8) ?usize {
    const sent = c.send(fd, bytes.ptr, bytes.len, 0);
    if (sent < 0) {
        return null;
    }

    return @intCast(sent);
}

// ── Threads And Time ──

/// `futexWait` sleeps while `word` holds `expected`, at most `timeout_ns`
/// when given. A signal can end it early. `__ulock_wait2` is what the
/// standard library's futex uses on macOS too.
pub fn futexWait(word: *const Atomic(u32), expected: u32, timeout_ns: ?u64) void {
    // A timeout of 0 means none, so a due one waits a nanosecond instead.
    const timeout = if (timeout_ns) |duration_ns| @max(duration_ns, 1) else 0;

    _ = c.__ulock_wait2(
        .{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true },
        &word.raw,
        expected,
        timeout,
        0,
    );
}

/// `futexWakeAll` wakes every thread sleeping on `word`. It makes only the
/// one system call, so a signal handler can call it.
pub fn futexWakeAll(word: *const Atomic(u32)) void {
    _ = c.__ulock_wake(
        .{ .op = .COMPARE_AND_WAIT, .WAKE_ALL = true, .NO_ERRNO = true },
        &word.raw,
        0,
    );
}

/// `exit` ends the process at once, from any thread or a signal handler.
pub fn exit(status: u8) noreturn {
    c._exit(status);
}

pub const Clock = enum { monotonic, realtime };

/// `readClockNs` reads one of the clocks every Mac has, which can't fail,
/// in nanoseconds.
pub fn readClockNs(clock: Clock) u64 {
    var time: c.timespec = undefined;
    _ = c.clock_gettime(switch (clock) {
        .monotonic => .MONOTONIC,
        .realtime => .REALTIME,
    }, &time);

    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

fn lastError() c.E {
    return c.errno(@as(c_int, -1));
}
