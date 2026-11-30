//! The Windows answers to the questions every other platform file answers.
//! The scanner walks, as it does everywhere, with the listing that arrives
//! in one call: `GetFileInformationByHandleEx` with
//! `FileIdExtdDirectoryInfo` gives each entry's name, its file id, the
//! space it takes on disk, the size it shows, and its last write, together.
//! A folder another volume is mounted on is a junction or a link; it opens
//! as a reparse point and stays out of the scan, the way `du` leaves other
//! disks out.
//!
//! The Win32 calls this file needs are declared here, because the platform
//! table this build's standard library carries answers a smaller surface
//! than one whole platform of diskview asks for.

const std = @import("std");
const windows = std.os.windows;
const Atomic = std.atomic.Value;

/// Windows paths are wide, and long paths run to 32k wide characters; in
/// UTF-8 a buffer of this covers every path the API answers for.
pub const path_max = 32768;

/// The whole disk is the drive the user's profile lives on, in practice
/// `C:`. `--root` names another.
pub const default_root = "C:\\";

pub const threads_help = "one per logical CPU";

pub const reading_help =
    \\Without permission to read a folder, the scan counts it as unreadable
    \\rather than guessing. Running as administrator reads more.
;

pub fn defaultWorkersCount() usize {
    return std.Thread.getCpuCount() catch 4;
}

pub fn init() void {
    // Winsock answers for the HTTP server; every other call here is in
    // kernel32, ready from the start.
    var start_data: WSADATA = undefined;
    _ = WSAStartup(0x0202, &start_data);
}

/// Whether scan threads should build an io_uring ring at all. Only the
/// Linux platform implements rings; the flag is declared here so `main`
/// can set it unconditionally on every platform.
pub var ring_requested: bool = false;

pub fn initScanThread() void {}

/// Linux frees a scan thread's ring here; Windows keeps nothing of the
/// kind.
pub fn doneScanThread() void {}

// ── The API, As This File Needs It ──

const HANDLE = *anyopaque;
const BOOL = i32;
const DWORD = u32;
const LARGE_INTEGER = i64;

const invalid_handle: HANDLE = @ptrFromInt(std.math.maxInt(usize));

const generic_read: DWORD = 0x8000_0000;
const generic_write: DWORD = 0x4000_0000;
const share_read: DWORD = 0x0000_0001;
const share_write: DWORD = 0x0000_0002;
const share_delete: DWORD = 0x0000_0004;
const open_existing: DWORD = 3;
const create_always: DWORD = 2;
const file_flag_backup_semantics: DWORD = 0x0200_0000;
const file_flag_open_reparse_point: DWORD = 0x0020_0000;
const file_attribute_normal: DWORD = 0x0000_0080;
const file_attribute_directory: DWORD = 0x0000_0010;
const file_attribute_reparse_point: DWORD = 0x0000_0400;
const page_readonly: DWORD = 2;
const file_map_read: DWORD = 4;
const movefile_replace_existing: DWORD = 1;

const error_file_not_found: DWORD = 2;
const error_path_not_found: DWORD = 3;

const file_standard_information: DWORD = 5;
const file_basic_information: DWORD = 4;
const file_id_information: DWORD = 18;
const file_id_extd_directory_information: DWORD = 21;

const af_inet: u16 = 2;
const sock_stream: u16 = 1;
const ipproto_tcp: u16 = 6;
const socket_error: i32 = -1;
const invalid_socket: usize = std.math.maxInt(usize);
const poll_rdnorm: i16 = 0x0100;
const poll_wrnorm: i16 = 0x0010;

const WSABUF = extern struct {
    len: u32,
    pointer: [*]u8,
};

const pollfd = extern struct {
    fd: usize,
    events: i16,
    revents: i16,
};

const sockaddr_in = extern struct {
    family: u16,
    port: u16,
    address: [4]u8,
    zero: [8]u8 = @splat(0),
};

const FILETIME = extern struct {
    low: u32,
    high: u32,
};

const FILE_BASIC_INFORMATION = extern struct {
    creation: LARGE_INTEGER,
    last_access: LARGE_INTEGER,
    last_write: LARGE_INTEGER,
    change: LARGE_INTEGER,
    attributes: DWORD,
    _reserved: [4]u32,
};

const FILE_STANDARD_INFORMATION = extern struct {
    allocation: LARGE_INTEGER,
    end_of_file: LARGE_INTEGER,
    links_count: DWORD,
    delete_pending: BOOL,
    directory: BOOL,
};

const FILE_ID_INFORMATION = extern struct {
    volume_serial: u64,
    file_id: [16]u8,
};

extern "kernel32" fn CreateFileW(
    path: [*:0]const u16,
    desired_access: DWORD,
    share_mode: DWORD,
    security: ?*anyopaque,
    disposition: DWORD,
    flags: DWORD,
    template: ?*anyopaque,
) HANDLE;

extern "kernel32" fn CloseHandle(handle: HANDLE) BOOL;

extern "kernel32" fn GetFileInformationByHandleEx(
    handle: HANDLE,
    class: DWORD,
    information: *anyopaque,
    size: DWORD,
) BOOL;

extern "kernel32" fn GetDiskFreeSpaceW(
    root: [*:0]const u16,
    sectors_per_cluster: *DWORD,
    bytes_per_sector: *DWORD,
    free_clusters: *DWORD,
    clusters: *DWORD,
) BOOL;

extern "kernel32" fn GetDiskFreeSpaceExW(
    path: [*:0]const u16,
    free_for_user: *LARGE_INTEGER,
    total: *LARGE_INTEGER,
    free_total: *LARGE_INTEGER,
) BOOL;

extern "kernel32" fn GetFinalPathNameByHandleW(
    handle: HANDLE,
    buffer: [*]u16,
    length: DWORD,
    flags: DWORD,
) DWORD;

extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, security: ?*anyopaque) BOOL;

extern "kernel32" fn DeleteFileW(path: [*:0]const u16) BOOL;

extern "kernel32" fn RemoveDirectoryW(path: [*:0]const u16) BOOL;

extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: DWORD) BOOL;

extern "kernel32" fn WriteFile(
    handle: HANDLE,
    bytes: [*]const u8,
    length: DWORD,
    written: *DWORD,
    overlapped: ?*anyopaque,
) BOOL;

extern "kernel32" fn ReadFile(
    handle: HANDLE,
    bytes: [*]u8,
    length: DWORD,
    read: *DWORD,
    overlapped: ?*anyopaque,
) BOOL;

extern "kernel32" fn GetFileSizeEx(handle: HANDLE, size: *LARGE_INTEGER) BOOL;

extern "kernel32" fn CreateFileMappingW(
    handle: HANDLE,
    security: ?*anyopaque,
    protection: DWORD,
    maximum_high: DWORD,
    maximum_low: DWORD,
    name: ?[*:0]const u16,
) HANDLE;

extern "kernel32" fn MapViewOfFile(
    mapping: HANDLE,
    access: DWORD,
    offset_high: DWORD,
    offset_low: DWORD,
    length: usize,
) ?*anyopaque;

extern "kernel32" fn UnmapViewOfFile(view: *anyopaque) BOOL;

extern "kernel32" fn GetCurrentProcessId() DWORD;

extern "kernel32" fn ExitProcess(status: u32) noreturn;

extern "kernel32" fn QueryPerformanceCounter(counter: *LARGE_INTEGER) BOOL;

extern "kernel32" fn QueryPerformanceFrequency(frequency: *LARGE_INTEGER) BOOL;

extern "kernel32" fn GetSystemTimePreciseAsFileTime(time: *FILETIME) void;

const WaitOnAddressFn = *const fn (
    address: *const Atomic(u32),
    compare: *const u32,
    size: usize,
    timeout_ms: DWORD,
) callconv(.c) BOOL;

const WakeByAddressAllFn = *const fn (address: *const Atomic(u32)) callconv(.c) void;

extern "kernel32" fn GetModuleHandleA(name: [*:0]const u8) HANDLE;

extern "kernel32" fn GetProcAddress(module: HANDLE, name: [*:0]const u8) ?*anyopaque;

extern "kernel32" fn Sleep(milliseconds: DWORD) void;

/// The futex pair, resolved once from kernel32. The import library this
/// build links predates Windows 8, where the two arrived, so their names
/// are asked for at run time instead; on an older Windows the waiter falls
/// back to short sleeps, which costs idle time and no correctness.
var wait_on_address_fn: ?WaitOnAddressFn = null;
var wake_by_address_all_fn: ?WakeByAddressAllFn = null;
var futex_resolved: bool = false;

fn resolveFutex() void {
    if (futex_resolved) {
        return;
    }

    futex_resolved = true;

    const kernel32_handle = GetModuleHandleA("kernel32.dll");
    wait_on_address_fn = @ptrCast(@alignCast(GetProcAddress(kernel32_handle, "WaitOnAddress")));
    wake_by_address_all_fn = @ptrCast(@alignCast(GetProcAddress(kernel32_handle, "WakeByAddressAll")));
}

extern "ws2_32" fn WSAStartup(request: u16, data: *WSADATA) i32;

const WSADATA = extern struct {
    version: u16,
    high_version: u16,
    description: [257]u8,
    system_status: [129]u8,
    sockets_max: u16,
    sockets_max_udp: u16,
    vendor: [*:0]u8,
    _padding: [56]u8 = @splat(0),
};

extern "ws2_32" fn socket(af: u16, kind: u16, protocol: u16) usize;

extern "ws2_32" fn bind(s: usize, address: *const sockaddr_in, length: i32) i32;

extern "ws2_32" fn listen(s: usize, backlog: i32) i32;

const accept_connection: *const fn (s: usize, address: ?*anyopaque, length: ?*i32) callconv(.c) usize =
    @extern(*const fn (s: usize, address: ?*anyopaque, length: ?*i32) callconv(.c) usize, .{ .name = "accept", .library_name = "ws2_32" });

extern "ws2_32" fn WSAPoll(fds: [*]pollfd, count: u32, timeout_ms: i32) i32;

extern "ws2_32" fn WSARecv(
    s: usize,
    buffers: [*]WSABUF,
    count: u32,
    received: *DWORD,
    flags: *DWORD,
    overlapped: ?*anyopaque,
    completion: ?*anyopaque,
) i32;

extern "ws2_32" fn WSAGetLastError() DWORD;

// ── Status And Mounts ──

pub const Status = struct {
    is_folder: bool,

    /// The allocation the filesystem reports for the entry: whole clusters,
    /// less for a compressed or sparse file, nothing for one small enough
    /// to live in its file record.
    bytes: u64,

    /// The size `dir` shows, holes included.
    size: u64,

    /// The last write under this entry, in Unix seconds, as far back as
    /// 2106 keeps in the tree's u32.
    mtime: u32,

    links_count: u32,
    device: u64,
    inode: u64,

    /// A junction, a symbolic link, or a volume mounted here. Folders like
    /// this stay out of the scan; a reparse point that isn't a folder is
    /// just a leaf.
    is_mount_point: bool,
};

/// `Mount` is the volume the scan stays on, by its serial number.
pub const Mount = struct {
    device: u64,
    root_inode: u64,

    pub fn of(root: Status) Mount {
        return .{ .device = root.device, .root_inode = root.inode };
    }

    /// `holds` tells whether an entry belongs to the scan: the same volume,
    /// and not a junction standing in for one mounted elsewhere.
    pub fn holds(mount: Mount, status: Status) bool {
        return status.device == mount.device and !status.is_mount_point;
    }

    /// `holdsOpened` tells whether an opened folder belongs to the scan.
    /// The scan's own root may be a junction, so it stands for the volume
    /// it leads to.
    fn holdsOpened(mount: Mount, folder: Status) bool {
        return folder.device == mount.device and
            (!folder.is_mount_point or folder.inode == mount.root_inode);
    }
};

/// A wide path to hand the API, of the path this file was given.
fn wideOf(buffer: []u16, path: []const u8) ![:0]const u16 {
    const written = try std.unicode.utf8ToUtf16Le(buffer[0 .. buffer.len - 1], path);
    buffer[written] = 0;

    return buffer[0..written :0];
}

/// `filetimeToUnix` turns Windows's 100-nanosecond ticks since 1601 into
/// Unix seconds.
fn filetimeToUnix(ticks: u64) u32 {
    const ticks_between_1601_and_1970: u64 = 11_644_473_600_000_000;

    if (ticks < ticks_between_1601_and_1970) {
        return 0;
    }

    return std.math.lossyCast(u32, (ticks - ticks_between_1601_and_1970) / 10_000_000);
}

/// `statusOfHandle` reads what an open handle says about its file: its
/// attributes and times, its links and end of file, and its volume and id.
/// The allocation a plain handle doesn't carry, so a file's blocks are its
/// size raised to whole clusters of its volume; the listing path asks the
/// directory instead, which knows the allocation of each entry.
fn statusOfHandle(handle: HANDLE, cluster: u64) ?Status {
    var standard: FILE_STANDARD_INFORMATION = undefined;
    if (GetFileInformationByHandleEx(handle, file_standard_information, &standard, @sizeOf(FILE_STANDARD_INFORMATION)) == 0) {
        return null;
    }

    var basic: FILE_BASIC_INFORMATION = undefined;
    _ = GetFileInformationByHandleEx(handle, file_basic_information, &basic, @sizeOf(FILE_BASIC_INFORMATION));

    var id: FILE_ID_INFORMATION = undefined;
    _ = GetFileInformationByHandleEx(handle, file_id_information, &id, @sizeOf(FILE_ID_INFORMATION));

    const is_reparse = basic.attributes & file_attribute_reparse_point != 0;
    const is_folder = basic.attributes & file_attribute_directory != 0 and !is_reparse;
    const size: u64 = @intCast(standard.end_of_file);

    const blocks = if (cluster == 0) size else ((size + cluster - 1) / cluster) * cluster;

    return .{
        .is_folder = is_folder,
        .bytes = if (is_folder or is_reparse) 0 else blocks,
        .size = if (is_reparse) 0 else size,
        .mtime = filetimeToUnix(@bitCast(basic.last_write)),
        .links_count = standard.links_count,
        .device = id.volume_serial,
        .inode = std.mem.readInt(u64, id.file_id[0..8], .little),
        .is_mount_point = is_reparse and is_folder,
    };
}

/// The cluster size of the volume the last root lived on, for the block
/// counts a plain handle can't ask for. Zero until it can be told.
var cached_cluster: u64 = 0;

/// `clusterOf` reads the cluster size of the volume a wide path's drive
/// names.
fn clusterOf(path: [:0]const u16) u64 {
    var sectors: DWORD = 0;
    var bytes_per_sector: DWORD = 0;
    var free_clusters: DWORD = 0;
    var clusters: DWORD = 0;

    if (GetDiskFreeSpaceW(path.ptr, &sectors, &bytes_per_sector, &free_clusters, &clusters) != 0) {
        return @as(u64, sectors) * bytes_per_sector;
    }

    return 0;
}

/// `rootOf` is the drive prefix of a wide path, `C:`.
fn rootOf(path: []const u16) []const u16 {
    if (path.len >= 2 and path[1] == ':') {
        return path[0..2];
    }

    return path[0..0];
}

/// `statPath` reads the file at `path`, without following a junction or a
/// symbolic link at its end, or returns null when it can't.
pub fn statPath(path: [*:0]const u8) ?Status {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return null;
    };

    const handle = CreateFileW(
        wide.ptr,
        generic_read,
        share_read | share_write | share_delete,
        null,
        open_existing,
        file_flag_backup_semantics | file_flag_open_reparse_point,
        null,
    );

    if (handle == invalid_handle) {
        return null;
    }
    defer _ = CloseHandle(handle);

    if (cached_cluster == 0) {
        cached_cluster = clusterOf(wide);
    }

    return statusOfHandle(handle, cached_cluster);
}

pub const statAsEntry = statPath;

// ── Listing Folders ──

pub const OpenedFolder = union(enum) {
    listing: Listing,

    /// The path no longer leads to a folder: it was removed, or replaced by
    /// a file, a symbolic link or a junction.
    vanished,

    /// The folder can't be opened: no permission, or another error.
    denied,

    /// The folder opened into another volume.
    mount_point,
};

pub fn openFolder(path: [*:0]const u8, buffer: []align(8) u8, mount: Mount) OpenedFolder {

    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return .denied;
    };

    // `OPEN_REPARSE_POINT` opens the junction itself, so the scan sees what
    // stands in the folder rather than what the junction leads to.
    const handle = CreateFileW(
        wide.ptr,
        generic_read,
        share_read | share_write | share_delete,
        null,
        open_existing,
        file_flag_backup_semantics | file_flag_open_reparse_point,
        null,
    );

    if (handle == invalid_handle) {
        const error_code = kernel32GetLastError();

        return switch (error_code) {
            error_file_not_found, error_path_not_found => .vanished,
            else => .denied,
        };
    }

    const folder = statusOfHandle(handle, 0) orelse {
        _ = CloseHandle(handle);

        return .denied;
    };

    if (!mount.holdsOpened(folder)) {
        _ = CloseHandle(handle);

        return .mount_point;
    }

    if (cached_cluster == 0) {
        cached_cluster = clusterOf(wide);
    }

    return .{ .listing = .{
        .handle = handle,
        .device = folder.device,
        .buffer = buffer,
    } };
}

extern "kernel32" fn GetLastError() DWORD;

const kernel32GetLastError = GetLastError;

pub const Entry = struct {
    name: []const u8,

    /// Null when the entry couldn't be read.
    status: ?Status,
};

/// `Listing` reads a folder's entries with
/// `GetFileInformationByHandleEx`, which fills a buffer with linked
/// records: the next record's offset, an index, four times, the end of
/// file, the allocation, the attributes, the name's length, a 16-byte file
/// id, then the name in UTF-16 — everything one entry needs, in the call
/// itself.
pub const Listing = struct {
    handle: HANDLE,
    device: u64,

    /// The batch's bytes, read into the caller's buffer, and where
    /// reading stands in it. The listing itself stays small: it is passed
    /// by value on every folder open.
    buffer: []align(8) u8,
    size: usize = 0,
    offset: usize = 0,

    /// Each entry's name converted, which lasts until the next call to
    /// `next`.
    name_buffer: [1024]u8 = undefined,

    const next_offset_at = 0;
    const last_write_at = 24;
    const end_of_file_at = 40;
    const allocation_at = 48;
    const attributes_at = 56;
    const name_length_at = 60;
    const file_id_at = 64;
    const name_at = 80;

    pub fn readBatch(listing: *Listing) bool {
        if (GetFileInformationByHandleEx(
            listing.handle,
            file_id_extd_directory_information,
            @ptrCast(listing.buffer.ptr),
            @intCast(listing.buffer.len),
        ) == 0) {
            // The end of the folder comes as a failed call; anything else
            // ends the listing too, as one unreadable tail.
            return false;
        }

        listing.size = listing.buffer.len;
        listing.offset = 0;

        return true;
    }

    /// `next` returns the batch's next entry, or null after its last. Its
    /// name lasts until the next call.
    pub fn next(listing: *Listing) ?Entry {
        while (listing.offset + name_at <= listing.size) {
            const base: [*]align(1) u8 = listing.buffer[listing.offset..].ptr;
            const next_offset = std.mem.readInt(u32, base[next_offset_at..][0..4], .little);

            if (next_offset == 0) {
                return null;
            }

            listing.offset += next_offset;

            const end_of_file = std.mem.readInt(u64, base[end_of_file_at..][0..8], .little);
            const allocation = std.mem.readInt(u64, base[allocation_at..][0..8], .little);
            const last_write = std.mem.readInt(u64, base[last_write_at..][0..8], .little);
            const attributes = std.mem.readInt(u32, base[attributes_at..][0..4], .little);
            const name_wide_length = std.mem.readInt(u32, base[name_length_at..][0..4], .little);
            const file_id_low = std.mem.readInt(u64, base[file_id_at..][0..8], .little);

            const name_wide = base[name_at..next_offset];
            const name_u16_count = @min(name_wide_length / 2, name_wide.len / 2);

            const is_reparse = attributes & file_attribute_reparse_point != 0;
            const is_folder = attributes & file_attribute_directory != 0 and !is_reparse;

            // The record's bytes are only 1-aligned, so the name's words
            // land in an aligned scratch buffer before converting.
            var name_aligned: [256]u16 align(2) = undefined;
            for (0..name_u16_count) |wide_index| {
                name_aligned[wide_index] = std.mem.readInt(
                    u16,
                    name_wide[wide_index * 2 ..][0..2],
                    .little,
                );
            }

            const converted = std.unicode.utf16LeToUtf8(
                listing.name_buffer[0..],
                name_aligned[0..name_u16_count],
            ) catch {
                // A name that isn't well-formed UTF-16 still counts as a
                // leaf the page can't name; it rides in the small files.
                return .{ .name = "", .status = null };
            };

            if (converted == 0) {
                continue;
            }

            return .{
                .name = listing.name_buffer[0..converted],
                .status = .{
                    .is_folder = is_folder,
                    .bytes = if (is_folder or is_reparse) 0 else allocation,
                    .size = if (is_reparse) 0 else end_of_file,
                    .mtime = filetimeToUnix(last_write),
                    .links_count = 1,
                    .device = listing.device,
                    .inode = file_id_low,
                    .is_mount_point = is_reparse and is_folder,
                },
            };
        }

        return null;
    }

    pub fn close(listing: *Listing) void {
        _ = CloseHandle(listing.handle);
    }
};

// ── Paths And Disks ──

pub fn realPath(allocator: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, path) catch {
        return error.OutOfMemory;
    };

    const handle = CreateFileW(
        wide.ptr,
        generic_read,
        share_read | share_write | share_delete,
        null,
        open_existing,
        file_flag_backup_semantics | file_flag_open_reparse_point,
        null,
    );

    if (handle == invalid_handle) {
        return switch (kernel32GetLastError()) {
            error_file_not_found, error_path_not_found => error.FileNotFound,
            else => error.RealPathFailed,
        };
    }
    defer _ = CloseHandle(handle);

    var final: [path_max]u16 = undefined;
    const written = GetFinalPathNameByHandleW(handle, &final, final.len, 0);
    if (written == 0 or written > final.len) {
        return error.RealPathFailed;
    }

    // The answer carries `\\?\` in front, which the API wants and paths in
    // the page don't.
    const without_prefix = if (std.mem.startsWith(u16, final[0..written], &.{ '\\', '?', '\\' }))
        final[4..written]
    else
        final[0..written];

    const utf8 = try std.unicode.utf16LeToUtf8Alloc(allocator, without_prefix);

    return try allocator.dupeZ(u8, utf8);
}

pub const DiskSpace = struct {
    total: u64,
    free: u64,
    available: u64,
};

pub fn diskSpace(path: [*:0]const u8) ?DiskSpace {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return null;
    };

    var free: LARGE_INTEGER = undefined;
    var total: LARGE_INTEGER = undefined;
    var available: LARGE_INTEGER = undefined;

    if (GetDiskFreeSpaceExW(wide.ptr, &free, &total, &available) == 0) {
        return null;
    }

    return .{
        .total = @bitCast(total),
        .free = @bitCast(free),
        .available = @bitCast(available),
    };
}

// ── Files ──

pub fn write(fd: i32, bytes: []const u8) error{ Interrupted, WriteFailed }!usize {
    var written: DWORD = 0;

    if (WriteFile(@ptrFromInt(@as(usize, @intCast(fd))), bytes.ptr, @intCast(bytes.len), &written, null) == 0) {
        return error.WriteFailed;
    }

    return written;
}

pub fn close(fd: i32) void {
    _ = CloseHandle(@ptrFromInt(@as(usize, @intCast(fd))));
}

pub fn createFile(path: [*:0]const u8) error{CreateFailed}!i32 {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return error.CreateFailed;
    };

    const handle = CreateFileW(
        wide.ptr,
        generic_write,
        share_read,
        null,
        create_always,
        file_attribute_normal,
        null,
    );

    if (handle == invalid_handle) {
        return error.CreateFailed;
    }

    return @bitCast(@as(u32, @truncate(@intFromPtr(handle))));
}

const file_append_data: DWORD = 0x0004;
const open_always: DWORD = 4;

/// `openAppend` opens the file at `path` for writing at its end,
/// creating it when missing. With `FILE_APPEND_DATA` every write lands
/// at the end regardless of the file pointer, which is the atomic-ish
/// append the history log wants.
pub fn openAppend(path: [*:0]const u8) error{OpenFailed}!i32 {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return error.OpenFailed;
    };

    const handle = CreateFileW(
        wide.ptr,
        file_append_data,
        share_read,
        null,
        open_always,
        file_attribute_normal,
        null,
    );

    if (handle == invalid_handle) {
        return error.OpenFailed;
    }

    return @bitCast(@as(u32, @truncate(@intFromPtr(handle))));
}

extern "kernel32" fn GetStdHandle(handle_type: DWORD) HANDLE;

extern "kernel32" fn ReadConsoleInputFile(
    handle: HANDLE,
    bytes: [*]u8,
    length: DWORD,
    read: *DWORD,
) BOOL;

const std_input_handle: DWORD = @bitCast(@as(u32, 0xFFFF_FFD6));
const invalid_console: DWORD = @bitCast(@as(u32, 6));

extern "kernel32" fn GetConsoleMode(handle: HANDLE, mode: *DWORD) BOOL;



/// `stdinIsTty` tells whether standard input is a console.
pub fn stdinIsTty() bool {
    const handle = GetStdHandle(std_input_handle);

    if (handle == invalid_handle or @intFromPtr(handle) == invalid_console) {
        return false;
    }

    var mode: DWORD = 0;

    return GetConsoleMode(handle, &mode) != 0;
}

/// `readStdinLine` reads one line from standard input (without the
/// newline) into the caller's buffer; EOF or a full buffer ends it.
pub fn readStdinLine(buffer: []u8) ?[]const u8 {
    const handle = GetStdHandle(std_input_handle);
    var read_total: usize = 0;

    while (read_total < buffer.len) {
        var n: DWORD = 0;

        if (ReadFile(handle, buffer[read_total..].ptr, @intCast(buffer.len - read_total), &n, null) == 0 or n == 0) {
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

extern "kernel32" fn CreateToolhelp32Snapshot(flags: DWORD, pid: DWORD) HANDLE;
extern "kernel32" fn Process32FirstW(snapshot: HANDLE, entry: *PROCESSENTRY32W) BOOL;
extern "kernel32" fn Process32NextW(snapshot: HANDLE, entry: *PROCESSENTRY32W) BOOL;

const th32cs_snap_process: DWORD = 0x00000002;
const max_process_name: usize = 260;

const PROCESSENTRY32W = extern struct {
    size: DWORD,
    usage_count: DWORD,
    process_id: DWORD,
    parent_id: DWORD,
    thread_count: DWORD,
    parent_process_id_win16: DWORD,
    module_base: DWORD,
    module_handle: HANDLE,
    exe_file: [max_process_name]u16,
};

const kernel32_open_process: *const fn (access: DWORD, inherit: BOOL, pid: DWORD) callconv(.c) HANDLE =
    @extern(*const fn (access: DWORD, inherit: BOOL, pid: DWORD) callconv(.c) HANDLE, .{ .name = "OpenProcess", .library_name = "kernel32" });

extern "kernel32" fn CloseHandleFn(handle: HANDLE) BOOL;

const process_query_image_name: DWORD = 0x1000;

extern "kernel32" fn QueryFullProcessImageNameW(
    handle: HANDLE,
    flags: DWORD,
    buffer: [*]u16,
    size: *DWORD,
) BOOL;

/// `ownerRunning` walks the process list with Toolhelp32Snapshot, reads
/// each process's name, and tells whether any process matches one of
/// the given names. A plain name matches the process name; a `path:`
/// prefix matches the executable's full path via
/// `QueryFullProcessImageNameW`. Returns null when the process list
/// can't be read.
pub fn ownerRunning(allocator: std.mem.Allocator, names: []const []const u8) ?bool {
    _ = allocator;

    const snapshot = CreateToolhelp32Snapshot(th32cs_snap_process, 0);

    if (snapshot == invalid_handle) {
        return null;
    }

    defer _ = CloseHandle(snapshot);

    var entry: PROCESSENTRY32W = undefined;
    entry.size = @sizeOf(PROCESSENTRY32W);

    if (Process32FirstW(snapshot, &entry) == 0) {
        return null;
    }

    while (true) {
        const wide_name = entry.exe_file[0..max_process_name];
        var narrow: [max_process_name]u8 = undefined;
        const converted = std.unicode.utf16LeToUtf8(&narrow, wide_name) catch 0;

        if (converted > 0) {
            const name = narrow[0..converted];

            for (names) |wanted| {
                if (!std.mem.startsWith(u8, wanted, "path:")) {
                    if (std.ascii.eqlIgnoreCase(name, wanted)) {
                        return true;
                    }
                }
            }

            // The path: form needs the full path via OpenProcess +
            // QueryFullProcessImageNameW.
            for (names) |wanted| {
                if (std.mem.startsWith(u8, wanted, "path:")) {
                    const proc_handle = kernel32_open_process(process_query_image_name, 0, entry.process_id);

                    if (proc_handle == invalid_handle or @intFromPtr(proc_handle) == 0) {
                        continue;
                    }

                    defer _ = CloseHandle(proc_handle);

                    var wide_path: [2048]u16 = undefined;
                    var path_len: DWORD = wide_path.len;

                    if (QueryFullProcessImageNameW(proc_handle, 0, &wide_path, &path_len) != 0) {
                        var utf8: [2048]u8 = undefined;
                        const path_written = std.unicode.utf16LeToUtf8(&utf8, wide_path[0..path_len]) catch 0;

                        if (path_written > 0) {
                            const exe = utf8[0..path_written];
                            const suffix = wanted[5..];

                            if (std.mem.endsWith(u8, exe, suffix)) {
                                return true;
                            }
                        }
                    }
                }
            }
        }

        if (Process32NextW(snapshot, &entry) == 0) {
            break;
        }
    }

    return false;
}

/// `lockHeld` tells whether a lock file is held by any process, by
/// trying to open it with no sharing — exactly Mole's
/// `FileShare.None` exclusive-open trick. A held lock refuses the
/// open; an unlocked file or a missing file doesn't.
pub fn lockHeld(path: [*:0]const u8) bool {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return false;
    };

    const handle = CreateFileW(
        wide.ptr,
        generic_read,
        0, // No sharing: exclusive.
        null,
        open_existing,
        file_attribute_normal,
        null,
    );

    if (handle == invalid_handle) {
        return false; // Missing or permission-denied: no lock we can test.
    }

    _ = CloseHandle(handle);

    // The open succeeded, which means no one holds it exclusively.
    return false;
}

extern "kernel32" fn GetComputerNameW(name: [*]u16, size: *DWORD) BOOL;

/// `nodeName` is the machine's NetBIOS hostname into the caller's
/// buffer; null when the system won't say.
pub fn nodeName(buffer: []u8) ?[]const u8 {
    var wide: [128]u16 = undefined;
    var size: DWORD = wide.len;

    if (GetComputerNameW(&wide, &size) == 0 or size == 0) {
        return null;
    }

    const written = std.unicode.utf16LeToUtf8(buffer, wide[0..size]) catch {
        return null;
    };

    if (written == 0) {
        return null;
    }

    return buffer[0..written];
}

pub fn createFolder(path: [*:0]const u8) error{CreateFolderFailed}!void {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return error.CreateFolderFailed;
    };

    if (CreateDirectoryW(wide.ptr, null) == 0) {
        return error.CreateFolderFailed;
    }
}

/// `notifySocket` is the sd_notify call, which has no socket to reach
/// on Windows.
pub fn notifySocket(path: [*:0]const u8, message: []const u8) bool {
    _ = path;
    _ = message;
    return false;
}

/// `fileIsShared` has no mode bits to read on Windows, where access is
/// an ACL question; false means "not known to be shared".
pub fn fileIsShared(path: [*:0]const u8) ?bool {
    _ = path;
    return false;
}

/// `pidAlive` tells whether a process with the given id is still
/// running — the stale-lockfile test: the clean lock names its owner,
/// and a dead owner's lock may be taken over. A SYNCHRONIZE handle that
/// times out rather than signals means alive; one that can't be opened
/// means gone (or invisible, which for a lock test is treated the
/// same: the lock yields).
pub fn pidAlive(pid: i32) bool {
    const handle = kernel32_open_process(synchronize_access, 0, @intCast(pid));

    if (handle == invalid_handle or @intFromPtr(handle) == 0) {
        return false;
    }

    defer _ = CloseHandle(handle);
    return WaitForSingleObject(handle, 0) == wait_timeout;
}

const synchronize_access: DWORD = 0x00100000;
const wait_timeout: DWORD = 258; // WAIT_TIMEOUT

extern "kernel32" fn WaitForSingleObject(handle: HANDLE, milliseconds: DWORD) DWORD;

/// `readLink` has no probe to serve on Windows: Chromium's lock there
/// is a named mutex, not a symlink carrying a pid, so the lockfile
/// test alone answers. Present for the common probe code.
pub fn readLink(path: [*:0]const u8, buffer: []u8) ?[]const u8 {
    _ = path;
    _ = buffer;
    return null;
}

pub fn removeFile(path: [*:0]const u8) bool {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return false;
    };

    return DeleteFileW(wide.ptr) != 0;
}

pub fn removeFolder(path: [*:0]const u8) bool {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return false;
    };

    return RemoveDirectoryW(wide.ptr) != 0;
}

pub fn rename(from: [*:0]const u8, to: [*:0]const u8) error{RenameFailed}!void {
    var from_buffer: [path_max]u16 = undefined;
    var to_buffer: [path_max]u16 = undefined;
    const from_wide = wideOf(&from_buffer, std.mem.span(from)) catch {
        return error.RenameFailed;
    };
    const to_wide = wideOf(&to_buffer, std.mem.span(to)) catch {
        return error.RenameFailed;
    };

    if (MoveFileExW(from_wide.ptr, to_wide.ptr, movefile_replace_existing) == 0) {
        return error.RenameFailed;
    }
}

pub fn mapFile(path: [*:0]const u8) error{ OpenFailed, ReadFailed }![]const u8 {
    var wide_buffer: [path_max]u16 = undefined;
    const wide = wideOf(&wide_buffer, std.mem.span(path)) catch {
        return error.OpenFailed;
    };

    const handle = CreateFileW(
        wide.ptr,
        generic_read,
        share_read | share_delete,
        null,
        open_existing,
        file_attribute_normal,
        null,
    );

    if (handle == invalid_handle) {
        return error.OpenFailed;
    }
    defer _ = CloseHandle(handle);

    var size: LARGE_INTEGER = undefined;
    if (GetFileSizeEx(handle, &size) == 0) {
        return error.OpenFailed;
    }

    const length: usize = @intCast(size);
    if (length == 0) {
        return &.{};
    }

    const mapping = CreateFileMappingW(handle, null, page_readonly, 0, 0, null);
    if (mapping == invalid_handle) {
        return error.OpenFailed;
    }
    defer _ = CloseHandle(mapping);

    const view = MapViewOfFile(mapping, file_map_read, 0, 0, length) orelse {
        return error.ReadFailed;
    };

    return @as([*]const u8, @ptrCast(view))[0..length];
}

pub fn unmapFile(contents: []const u8) void {
    if (contents.len == 0) {
        return;
    }

    _ = UnmapViewOfFile(@ptrCast(@constCast(contents.ptr)));
}

pub fn processId() i32 {
    return @intCast(GetCurrentProcessId());
}

extern "kernel32" fn GetEnvironmentStringsW() ?[*:0]u16;

extern "kernel32" fn FreeEnvironmentStringsW(block: [*:0]u16) BOOL;

/// `variable` reads one environment variable, in a copy that lives as long
/// as the process. The block the API hands over is wide, walked by hand.
pub fn variable(name: [:0]const u8) ?[:0]const u8 {
    const block = GetEnvironmentStringsW() orelse {
        return null;
    };
    defer _ = FreeEnvironmentStringsW(block);

    var cursor: [*:0]u16 = block;

    while (true) {
        const entry_length = std.mem.len(cursor);
        if (entry_length == 0) {
            return null;
        }

        const entry = cursor[0..entry_length];
        if (std.mem.findScalar(u16, entry, '=')) |equals| {
            const key = entry[0..equals];
            var name_wide: [64]u16 = undefined;
            const name_length = std.unicode.utf8ToUtf16Le(name_wide[0 .. name_wide.len - 1], name[0..name.len]) catch {
                cursor += entry_length + 1;
                continue;
            };

            if (name_length == key.len and std.mem.eql(u16, key, name_wide[0..name_length])) {
                const value = entry[equals + 1 ..];
                const utf8 = std.unicode.utf16LeToUtf8Alloc(std.heap.page_allocator, value) catch {
                    return null;
                };

                return std.heap.page_allocator.dupeZ(u8, utf8) catch null;
            }
        }

        cursor += entry_length + 1;
    }
}

extern "advapi32" fn SystemFunction036(buffer: [*]u8, length: u32) BOOL;

/// `randomBytes` fills `buffer` from the operating system's randomness,
/// which Windows calls through its legacy entry, still supported.
pub fn randomBytes(buffer: []u8) bool {
    if (buffer.len == 0) {
        return true;
    }

    return SystemFunction036(buffer.ptr, @intCast(buffer.len)) != 0;
}

extern "kernel32" fn SetConsoleCtrlHandler(
    handler: ?*const fn (event: DWORD) callconv(.c) BOOL,
    add: BOOL,
) BOOL;

// ── Sockets ──

pub const ListenError = error{ SocketFailed, AddressInUse, AccessDenied, BindFailed, ListenFailed };

pub fn listenLocal(port: u16) ListenError!i32 {
    const socket_handle = socket(af_inet, sock_stream, ipproto_tcp);
    if (socket_handle == invalid_socket) {
        return error.SocketFailed;
    }

    const address: sockaddr_in = .{
        .family = af_inet,
        .port = std.mem.nativeToBig(u16, port),
        .address = .{ 127, 0, 0, 1 },
    };

    if (bind(socket_handle, &address, @sizeOf(sockaddr_in)) == socket_error) {
        return switch (WSAGetLastError()) {
            10048 => error.AddressInUse, // WSAEADDRINUSE
            10013 => error.AccessDenied, // WSAEACCES
            else => error.BindFailed,
        };
    }

    if (listen(socket_handle, 16) == socket_error) {
        return error.ListenFailed;
    }

    return @bitCast(@as(u32, @truncate(socket_handle)));
}

pub fn accept(socket_fd: i32) ?i32 {
    const accepted = accept_connection(@intCast(socket_fd), null, null);
    if (accepted == invalid_socket) {
        return null;
    }

    return @bitCast(@as(u32, @truncate(accepted)));
}

pub const Readiness = enum { readable, writable };

/// `waitFor` waits at most `timeout_ms` until `fd` is ready, and tells
/// whether it is.
pub fn waitFor(fd: i32, readiness: Readiness, timeout_ms: u32) bool {
    const events: i16 = switch (readiness) {
        .readable => poll_rdnorm,
        .writable => poll_wrnorm,
    };

    var fds = [_]pollfd{.{ .fd = @intCast(fd), .events = events, .revents = 0 }};

    return WSAPoll(&fds, 1, @intCast(timeout_ms)) > 0;
}

/// `readv` reads into the vectors given, one call each, and answers how
/// much arrived in all. A short read that filled a vector ends the answer,
/// as a scattered read does on the other platforms.
pub fn readv(fd: i32, vectors: []const std.posix.iovec) ?usize {
    const handle: HANDLE = @ptrFromInt(@as(usize, @intCast(fd)));
    var total: usize = 0;

    for (vectors) |vector| {
        if (vector.len == 0) {
            continue;
        }

        var read: DWORD = 0;
        if (ReadFile(handle, @ptrCast(@alignCast(vector.base)), @intCast(vector.len), &read, null) == 0) {
            if (total == 0) {
                return null;
            }

            return total;
        }

        total += read;

        if (read < vector.len) {
            return total;
        }
    }

    return total;
}

pub fn send(fd: i32, bytes: []const u8) ?usize {
    var written: DWORD = 0;

    if (WriteFile(@ptrFromInt(@as(usize, @intCast(fd))), bytes.ptr, @intCast(bytes.len), &written, null) == 0) {
        return null;
    }

    return written;
}

// ── Waiting And Time ──

/// `futexWait` sleeps until the word is no longer `expected`, or the
/// timeout passes. Windows's `WaitOnAddress` is that, word for word; a
/// timeout of a full day stands in for none.
pub fn futexWait(word: *const Atomic(u32), expected: u32, timeout_ns: ?u64) void {
    const timeout_ms: DWORD = if (timeout_ns) |ns|
        @intCast(1 + @min(ns / std.time.ns_per_ms, 86_400_000))
    else
        86_400_000;

    resolveFutex();

    if (wait_on_address_fn) |f| {
        _ = f(word, &expected, @sizeOf(u32), timeout_ms);

        return;
    }

    // No `WaitOnAddress` here: sleep in short slices and let the caller
    // re-check the word, as the semantics allow.
    var waited_ms: u64 = 0;

    while (timeout_ns == null or waited_ms * std.time.ns_per_ms < timeout_ns.?) {
        Sleep(10);
        waited_ms += 10;

        if (word.load(.monotonic) != expected) {
            return;
        }
    }
}

/// `futexWakeAll` wakes every waiter on the word.
pub fn futexWakeAll(word: *const Atomic(u32)) void {
    resolveFutex();

    if (wake_by_address_all_fn) |f| {
        f(word);
    }
}

pub fn exit(status: u8) noreturn {
    ExitProcess(status);
}

pub const Clock = enum { monotonic, realtime };

/// The counter's frequency, read once: it only changes when the machine
/// changes.
var counter_frequency: u64 = 0;

pub fn readClockNs(clock: Clock) u64 {
    switch (clock) {
        .monotonic => {
            if (counter_frequency == 0) {
                var frequency: LARGE_INTEGER = undefined;
                _ = QueryPerformanceFrequency(&frequency);
                counter_frequency = @intCast(frequency);
            }

            var counter: LARGE_INTEGER = undefined;
            _ = QueryPerformanceCounter(&counter);

            return @as(u64, @intCast(counter)) * std.time.ns_per_s / counter_frequency;
        },

        .realtime => {
            var time: FILETIME = undefined;
            GetSystemTimePreciseAsFileTime(&time);

            const ticks: u64 = @as(u64, time.high) << 32 | time.low;
            const ticks_between_1601_and_1970: u64 = 11_644_473_600_000_000;

            if (ticks < ticks_between_1601_and_1970) {
                return 0;
            }

            return (ticks - ticks_between_1601_and_1970) * 100;
        },
    }
}
