//! diskview shows where a disk's space went. It scans one filesystem and
//! serves a page that draws the folders as a map: each folder is a box whose
//! area is its size, with its contents inside, and you click your way down.
//!
//! `diskview --help` explains its flags; see `help_text`. The page,
//! `index.html`, is embedded in the executable, gzipped by build.zig. It
//! asks for one folder at a time and polls for changes; the HTTP section
//! lists its requests.
//!
//! ## Scanning
//!
//! Worker threads (default: one per CPU, at most 6 on macOS) list folders:
//! on Linux with `getdents64` and a `statx` for every entry, on macOS with
//! `getattrlistbulk`, which returns a batch of entries with what diskview
//! reads about them; see platform/. A worker lists the subfolders it finds
//! itself, depth first, and hands some to a shared queue when other workers
//! run out of work. Sizes are allocated blocks, as `du` counts them, and
//! each file counts once. Within one mount, folders form a tree and only
//! hard links give a file several paths. So the scan stays on the root's
//! mount (see `Tree.isOnRootMount`), and a file with several hard links is
//! split evenly across its names (see `Worker.nameBytes`).
//!
//! ## Replacing folders
//!
//! Every scan builds new nodes for the folder it scans and everything below
//! it. The first scan without a snapshot is live: it fills the empty root in
//! place, and the page watches it grow. Every other scan is staged: its new
//! folder has no parent while it is built, so the page keeps showing the old
//! folder, and when the scan is done the new folder takes the old one's
//! place in its parent's list of children.
//!
//! The tree is saved as a snapshot once rescans have stopped for a few
//! seconds, and before diskview exits. The next start shows that snapshot at
//! once, while the full scan builds a new tree behind it. The page switches
//! when the scan completes, and every folder then shows how much it changed
//! since the snapshot: each node keeps its path's size in the snapshot.
//!
//! ## Memory
//!
//! Each scan allocates its nodes in memory of its own, a `ScanMemory`, all at
//! or below the folder it scanned. When a replaced folder takes that folder
//! out of the tree, the memory is retired, and the HTTP thread frees it
//! between two requests. A rescan of the whole tree frees everything the
//! previous tree used; a rescan of one folder frees what it replaced once
//! the scan that built those nodes is replaced as a whole.
//!
//! ## Sharing the tree without locks
//!
//! Each folder is listed by one worker, which alone creates and links its
//! children, and only the coordinator thread puts a finished folder in
//! place. A node is complete before it is linked with a release store, and
//! readers load links with acquire. Sizes are atomic counters that grow
//! while a scan runs. The HTTP thread is the only reader that can still be
//! looking at a replaced folder, and it holds no node between requests,
//! which is when it frees retired memory.

const std = @import("std");
const builtin = @import("builtin");
const Atomic = std.atomic.Value;
const assert = std.debug.assert;

/// `platform` makes the system calls, and the rest of diskview doesn't
/// know which system it runs on. Each platform file declares the same names.
const platform = switch (builtin.os.tag) {
    .linux => @import("platform/linux.zig"),
    .macos => @import("platform/macos.zig"),
    .windows => @import("platform/windows.zig"),
    else => @compileError("diskview runs on Linux, macOS and Windows"),
};

/// `removal` guards and performs the removals the page asks for.
const removal = @import("removal.zig");

/// `config` parses the settings and the cleanup policy;
/// `history_mod` reads and writes the scan-history JSONL log;
/// `classify` is the tag tables for what kind of data each node holds.
const config = @import("config.zig");
const history_mod = @import("history.zig");
const classify = @import("classify.zig");
const probe = @import("probe.zig");

/// Resolved once in `main` and read everywhere: where this machine keeps
/// diskview's cache, config and state. Null until then.
var app_paths: ?config.PathSet = null;

/// The folder globs the scan prunes (config `[scan] skip` + `--skip`)
/// and the depth cap, read by the scan workers directly. Empty globs
/// and depth 0 (unlimited) cost nothing per folder.
var scan_skip_globs: []const []const u8 = &.{};
var scan_max_depth: u32 = 0;

/// `--incremental`: a full scan reuses the measured subtree of any
/// folder whose identity and write time match the tree it replaces.
var scan_incremental = false;

/// The settings from config.conf, loaded once in `main`; defaults until
/// then.
var app_settings: config.Settings = .{};

/// The machine's hostname for history lines, captured once in `main`.
var host_name_buffer: [256]u8 = undefined;
var host_name: []const u8 = "";

/// A stripped build, such as `zig build release`, has no names for a stack
/// trace, so it also leaves out the fault handler, which would bring the
/// stack-trace code and `std.Io` back (about 250 KB), and the signal stack
/// each thread gets for it. Log messages, such as the error `main` returns,
/// go through `printToStderr` in every build.
pub const std_options: std.Options = options: {
    var configured: std.Options = .{ .logFn = logToStderr };

    if (builtin.strip_debug_info) {
        configured.enable_segfault_handler = false;
        configured.signal_stack_size = null;
    }

    break :options configured;
};

pub const panic = std.debug.FullPanic(if (builtin.strip_debug_info)
    panicWithoutTrace
else
    std.debug.defaultPanic);

/// On Linux, Zig 0.16's startup places each thread's control block right
/// after the thread-local data, aligned only as that data is
/// (`computeAreaDesc` in std/os/linux/tls.zig), and then checks that the
/// block is 8-byte aligned. In a stripped build, the SMP allocator's 4-byte
/// thread index is the only thread-local, so startup panicked before `main`.
/// This 8-byte one keeps the block aligned; `main` refers to it so the
/// linker keeps it.
threadlocal var tls_alignment: u64 = 0;

/// `main` takes `Init.Minimal` rather than `Init`: the full one sets up
/// `std.Io.Threaded`, whose every operation the linker keeps, whether or not
/// diskview calls it, which would be about 300 KB of the release build.
/// diskview makes the few system calls it needs itself; see platform/.
pub fn main(init: std.process.Init.Minimal) !void {
    std.mem.doNotOptimizeAway(&tls_alignment);

    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const arena = arena_state.allocator();
    const args = try init.args.toSlice(arena);

    // ── Config Before Everything ──

    // The config file loads before the command line is parsed, because
    // the file carries the defaults the flags override: precedence is
    // CLI > config > built-ins, one rule, everywhere. It loads before
    // the subcommands too, because they record scans in the history log
    // through these same globals.
    const paths = try pathSetFor(arena, init);
    app_paths = paths;
    app_settings = config.Settings.load(
        arena,
        try paths.settings_file(arena),
    ) catch .{};
    applyClassifyNames(arena, &app_settings);
    host_name = platform.nodeName(&host_name_buffer) orelse "";

    platform.init();

    // Subcommands: `diskview history`, `diskview clean`, and friends.
    // Anything whose first argument starts with `-` — or an unknown
    // positional — falls through to the flag parser, so the server and
    // the headless modes work exactly as before.
    if (args.len > 1 and args[1].len > 0 and args[1][0] != '-') {
        const subcommand = args[1];

        if (std.mem.eql(u8, subcommand, "history")) {
            return cmdHistory(arena, init, args[2..]);
        }

        if (std.mem.eql(u8, subcommand, "report")) {
            return cmdReport(arena, init, args[2..]);
        }

        if (std.mem.eql(u8, subcommand, "explain")) {
            return cmdExplain(arena, init, args[2..]);
        }

        if (std.mem.eql(u8, subcommand, "config")) {
            return cmdConfig(arena, init, args[2..]);
        }

        if (std.mem.eql(u8, subcommand, "policy")) {
            return cmdPolicy(arena, init, args[2..]);
        }

        if (std.mem.eql(u8, subcommand, "rm")) {
            return cmdRm(arena, init, args[2..]);
        }

        if (std.mem.eql(u8, subcommand, "clean")) {
            return cmdClean(arena, init, args[2..]);
        }
    }

    const options = try parseArgs(arena, args, &app_settings) orelse {
        // The help was printed.
        return;
    };

    // The scan workers read these directly; empty globs cost nothing.
    scan_skip_globs = options.skip;
    scan_max_depth = app_settings.scan_max_depth;
    scan_incremental = options.incremental;

    // ── Check The Root And The Port ──

    // The root's real path starts every path the page sees and names the
    // snapshot, so `.`, a trailing slash or a symbolic link means the folder
    // itself, wherever diskview is started.
    const root_path = platform.realPath(arena, options.root) catch |err| switch (err) {
        error.FileNotFound => exitWithError("can't scan {s}: it doesn't exist", .{options.root}),
        else => exitWithError("can't scan {s}: {t}", .{ options.root, err }),
    };

    if (!isDirOnDisk(root_path)) {
        exitWithError("can't scan {s}: it isn't a folder", .{root_path});
    }

    // ── Headless ──

    // The paths and settings loaded before the flags were parsed serve
    // the server mode and the history log below; see `main`'s start.

    const snapshot_path = try snapshotPath(arena, paths.cache_dir, root_path);

    // `--runonce` answers on stdout and exits: no port, no server, no
    // removal. With `=cache` it answers from the last scan's snapshot
    // when one exists, and a fresh scan saves its snapshot for the next.
    if (options.runonce) {
        try runOnce(arena, root_path, snapshot_path, options);

        return;
    }

    // The port is taken before the scan starts, so a port in use stops
    // diskview before it scans for seconds.
    const socket = platform.listenLocal(options.port) catch |err| switch (err) {
        error.AddressInUse => exitWithError("port {d} is in use; pass --port to choose another", .{
            options.port,
        }),
        error.AccessDenied => exitWithError("port {d} needs root; pass --port with 1024 or more", .{
            options.port,
        }),
        else => exitWithError("can't listen on 127.0.0.1:{d}: {t}", .{ options.port, err }),
    };

    // ── Start ──

    // The port is taken and the first answer is on its way: a systemd
    // unit of Type=notify is ready now.
    notifySystemd(init);

    // The workers allocate concurrently. In ReleaseSafe, `init.gpa` is the
    // debug allocator, whose single lock made them wait on each other; the
    // SMP allocator keeps its state per thread.
    const gpa = std.heap.smp_allocator;

    const tree = try Tree.create(gpa, root_path, snapshot_path, options.workers_count);

    // The last run's snapshot is shown until the first scan completes;
    // without one, the page sees an empty root that the first scan fills.
    if (loadSnapshot(tree)) {
        printToStderr("diskview: showing the snapshot of {s} from {d} s ago\n", .{
            root_path,
            unixSeconds() - tree.snapshot_taken,
        });
    } else |_| {
        try tree.createEmptyRoot();
    }

    installExitHandlers();

    // ── Removal ──

    // The guard compares paths against the root, the home directory and
    // the root's mount. A home that can't be resolved leaves the field
    // null, and the rules that need it refuse: missing information fails
    // closed.
    const guard = try arena.create(removal.Guard);
    guard.* = .{
        .root_path = root_path,
        .home_path = if (homeVariable(init)) |home_env|
            platform.realPath(arena, home_env) catch null
        else
            null,
        .mount = tree.mount,
    };

    // The removal token is born once per run, and the page that gets it
    // sends it back with every removal request; see `Server.token`. The
    // hex lands in memory that outlives `main`'s helpers, since servers
    // copy the `Server` around as they answer.
    var token: ?*const [Server.token_length]u8 = null;
    var token_raw: [16]u8 = undefined;

    if (options.read_only) {
        printToStderr("diskview: read-only; removals are off\n", .{});
    } else if (randomBytes(&token_raw)) {
        const hex_characters = "0123456789abcdef";
        const hex = try gpa.create([Server.token_length]u8);

        for (token_raw, 0..) |byte, index| {
            hex[index * 2] = hex_characters[byte >> 4];
            hex[index * 2 + 1] = hex_characters[byte & 15];
        }

        token = hex;
    } else {
        // Without randomness there is no token worth having, so removal
        // stays off rather than on with a guessable one.
        printToStderr("diskview: can't read /dev/urandom; removals are off\n", .{});
    }

    // The coordinator saves the snapshot recursively, one stack frame per
    // folder level, so it gets a deep stack.
    const coordinator = try spawnThread(64 << 20, .{ .coordinator = tree });
    coordinator.detach();

    printToStderr("diskview: {d} threads scanning {s}, serving http://127.0.0.1:{d}/\n", .{
        tree.workers_count,
        root_path,
        options.port,
    });

    const server: Server = .{
        .tree = tree,
        .allowed_hosts = options.allowed_hosts,
        .guard = guard,
        .token = token,
    };
    server.serve(socket);}

/// `exitWithError` reports why diskview can't start, on standard error, and
/// exits with status 1.
fn exitWithError(comptime format: []const u8, args: anytype) noreturn {
    printToStderr("diskview: " ++ format ++ ".\n", args);
    std.process.exit(1);
}

/// `printToStderr` formats a message on standard error, in one write when it
/// fits the buffer.
fn printToStderr(comptime format: []const u8, args: anytype) void {
    var buffer: [8 * 1024]u8 = undefined;
    var stderr: FileWriter = .init(2, &buffer);

    stderr.interface.print(format, args) catch {};
    stderr.interface.flush() catch {};
}

fn logToStderr(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    _ = scope;

    printToStderr("diskview: " ++ level.asText() ++ ": " ++ format ++ "\n", args);
}

/// `panicWithoutTrace` reports a panic in a stripped build, where a stack
/// trace would have no names, and aborts, so the system can keep a core.
fn panicWithoutTrace(message: []const u8, first_trace_address: ?usize) noreturn {
    @branchHint(.cold);

    _ = first_trace_address;

    // Plain writes, without formatting or allocation, still work when the
    // panic came from either.
    for ([_][]const u8{ "diskview: panic: ", message, "\n" }) |part| {
        writeAll(2, part) catch {
            break;
        };
    }

    std.process.abort();
}

// ─── Command Line ─────────────────────────────────────────────────────────
//
// `-h` and `--help` print the help wherever they are on the line. Every
// flag has a value, given as the next argument or after "=" in the same one,
// as `--port 8094` or `--port=8094`. A wrong command line says what is wrong
// on standard error and exits with status 2.

const help_text = std.fmt.comptimePrint(
    \\diskview - a treemap for du, about 10x faster, that can also free
    \\what it finds, from the browser or the command line
    \\
    \\Scans a filesystem on all cores and shows what is using the space in your
    \\browser. The last scan is cached in ~/.cache/diskview, so the next start
    \\is instant. The full guide: docs/USAGE.md in the source tree.
    \\
    \\Usage: diskview [flags]            scan, then serve http://127.0.0.1:8093/
    \\       diskview <command> [args]   a command, below
    \\
    \\Looking, changing nothing:
    \\
    \\  report                Where the space is, by kind: byte totals per
    \\                        tag, what a clean may take beside what it may
    \\                        not. --root DIR, --json.
    \\  explain PATH...       Every layer's verdict on each path — tag,
    \\                        never-touch, guard, policy, owner — and what
    \\                        clean would do with it. No scan.
    \\  history [ROOT]        Size of ROOT over time, from the history log.
    \\                        --spark, --csv, --json, --last N, --since 7d.
    \\                        `history verify` checks the log's hash chain.
    \\  config                Where the files live and what is set.
    \\                        --check names every unknown config key.
    \\  policy validate [F]   Check a policy file parses; default: the
    \\                        config folder's policy.conf.
    \\
    \\Removing:
    \\
    \\  clean                 Remove what the policy allows and the age gate
    \\                        passes: caches, build output, logs, dependency
    \\                        stores. Prints the plan and asks; --yes runs it;
    \\                        --dry-run is the plan alone; --json is the plan
    \\                        as JSON. Also: --root DIR, --policy FILE,
    \\                        --tags a,b, --min-age 7d, --permanent,
    \\                        --allow-fraction N, --force-permanent.
    \\                        In two phases: --plan-out FILE writes the plan
    \\                        for review, --execute FILE --yes runs exactly
    \\                        that, and refuses if the policy changed since.
    \\  rm PATH...            Remove the named paths, through the same
    \\                        guards and deny rules. Trash by default;
    \\                        --permanent, or --trash to say so. Asks unless
    \\                        --yes.
    \\
    \\Flags:
    \\
    \\  --root <path>         Directory to scan. Default: {s}
    \\  -p, --port <port>     Port to listen on, on 127.0.0.1. Default: 8093
    \\  --threads <n>         Scanner threads. Default: {s}
    \\  --read-only           The page can look, never delete, and clean
    \\                        and rm refuse while it is set.
    \\  --runonce[=FORMAT]    Scan once, print, exit: no server, no port.
    \\                        A ranked summary by default; =json one JSON
    \\                        document; =cache the last scan's snapshot;
    \\                        =cache,json both. --noui is the same.
    \\  --incremental         A full scan reuses the measured subtree of
    \\                        every folder whose identity and write time
    \\                        match the last scan.
    \\  --skip <glob>         Never descend into folders matching this path
    \\                        glob (** crosses folders, * stays in one).
    \\                        Repeatable; also [scan] skip in the config.
    \\  --allow-host <name>   Also answer to this host name (see Remote
    \\                        access). Repeatable.
    \\  -h, --help            Show this help.
    \\
    \\Values can be given as `--flag value` or `--flag=value`. The scan and
    \\server flags each have a config-file counterpart, and a flag always
    \\wins; run `diskview config`.
    \\{s}
    \\
    \\## Remote access
    \\
    \\diskview listens on 127.0.0.1 only. To look at another machine's disk:
    \\
    \\  SSH         ssh -L 8093:127.0.0.1:8093 host
    \\              then open http://127.0.0.1:8093/ locally
    \\
    \\  Tailscale   tailscale serve --bg 8093        (on the host)
    \\              then open https://<host>.<tailnet>.ts.net/
    \\
    \\  Own proxy   diskview --allow-host disk.example.com
    \\
    \\It only answers requests whose Host header is an IP address, localhost,
    \\a name without dots, or a *.ts.net name. That stops a website open in
    \\your browser from reading your directory names (DNS rebinding) or
    \\triggering rescans (CSRF). Any other name, such as your proxy's domain,
    \\has to be passed with --allow-host.
    \\
    \\## Exit status
    \\
    \\  0       done — the scan, the report, the removal; or help was shown
    \\  1       refused or failed; the reason is on stderr: a refused path,
    \\          an invalid policy, another clean already running, a broken
    \\          history chain, unknown keys from `config --check`
    \\  2       a bad command line, or clean/rm without --yes when standard
    \\          input is not a terminal
    \\  128+n   stopped by signal n (130 for Ctrl-C)
, .{ platform.default_root, platform.threads_help, platform.reading_help });

const Options = struct {
    root: []const u8 = platform.default_root,
    port: u16 = 8093,
    workers_count: usize,
    allowed_hosts: []const []const u8 = &.{},

    /// Folder globs the scan prunes without reading — the config file's
    /// `[scan] skip` plus `--skip`, or empty. The workers read the same
    /// list from `scan_skip_globs`.
    skip: []const []const u8 = &.{},

    /// `--incremental`: reuse unchanged subtrees in a full scan.
    incremental: bool = false,

    /// `--read-only` keeps the removal endpoints off: the page can look,
    /// never delete. Removal is on by default, guarded; see `removal.zig`.
    read_only: bool = false,

    /// `--io-uring` is recognised only to be refused with the reason; see
    /// `parseArgs`. The field stays so the config's `[scan] io-uring`
    /// key parses, and means nothing.
    io_uring: bool = false,

    /// `--runonce` scans once, writes a ranked summary to stdout, and
    /// exits without serving. `--runonce=json` writes the same scan as
    /// one JSON document instead. `--runonce=cache` answers from the
    /// snapshot of the last scan when there is one, and saves this
    /// scan's. `--noui` is an alias. No server starts, and nothing is
    /// ever removed.
    runonce: bool = false,
    runonce_json: bool = false,
    runonce_cache: bool = false,
};

const Flag = enum { root, port, threads, allow_host, skip, incremental, read_only, runonce, io_uring };

/// `parseArgs` reads the command line into options, starting from the
/// settings the config file already chose: an explicit flag wins, the
/// file's value stands otherwise. It prints the help and returns null
/// when the line asks for help.
fn parseArgs(arena: std.mem.Allocator, args: []const [:0]const u8, settings: *const config.Settings) !?Options {
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try writeAll(1, help_text);

            return null;
        }
    }

    var options: Options = .{
        .root = if (settings.scan_root) |root| root else platform.default_root,
        .workers_count = if (settings.scan_threads > 0)
            settings.scan_threads
        else
            platform.defaultWorkersCount(),
        .port = if (settings.server_port > 0) settings.server_port else 8093,
        .read_only = settings.server_read_only,
        .io_uring = false, // The config's [scan] io-uring is ignored; see `parseArgs`.
        .incremental = settings.scan_incremental,
    };

    var allowed_hosts: std.ArrayList([]const u8) = .empty;
    try allowed_hosts.appendSlice(arena, settings.server_allow_hosts);

    var skip_globs: std.ArrayList([]const u8) = .empty;
    try skip_globs.appendSlice(arena, settings.scan_skip);

    var index: usize = 1;

    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (!std.mem.startsWith(u8, arg, "-")) {
            exitWithUsageError("unexpected argument '{s}'; to scan that folder, pass --root {s}", .{
                arg,
                arg,
            });
        }

        var name: []const u8 = arg;
        var inline_value: ?[]const u8 = null;

        if (std.mem.cutScalar(u8, arg, '=')) |parts| {
            name = parts[0];
            inline_value = parts[1];
        }

        const flag = flagNamed(name) orelse
            exitWithUsageError("unknown flag '{s}'", .{name});

        // A switch with no value: `--read-only` means what it says, and
        // so does `--runonce`, which takes an optional `=json` output
        // format instead.
        //
        // `--io-uring` is refused: on a real ring the batched read waits
        // forever for completions and ignores SIGTERM while it does.
        // The reader was removed rather than left behind a switch that
        // wedges; it is in the git history for whoever understands the
        // hang. The flag keeps its refusal so old scripts get an answer.
        if (flag == .io_uring) {
            exitWithUsageError("--io-uring is disabled: the batched read hangs on a real ring and can't be interrupted; the plain read is as fast", .{});
        }
        if (flag == .read_only) {
            options.read_only = true;
            continue;
        }

        if (flag == .incremental) {
            options.incremental = true;
            continue;
        }

        if (flag == .runonce) {
            options.runonce = true;

            if (inline_value) |format| {
                // The formats combine: `=cache,json` answers from the
                // snapshot and writes JSON. Order doesn't matter.
                var wants_json = false;
                var wants_cache = false;

                var parts = std.mem.tokenizeScalar(u8, format, ',');
                while (parts.next()) |part| {
                    if (std.mem.eql(u8, part, "json")) {
                        wants_json = true;
                    } else if (std.mem.eql(u8, part, "cache")) {
                        wants_cache = true;
                    } else {
                        exitWithUsageError("--runonce takes no value, or =json, =cache, =cache,json — not '{s}'", .{format});
                    }
                }

                options.runonce_json = wants_json;
                options.runonce_cache = wants_cache;
            }

            continue;
        }

        // Without "=", the value is the next argument.
        const text = inline_value orelse next: {
            index += 1;

            if (index == args.len) {
                exitWithUsageError("flag '{s}' requires a value", .{name});
            }

            break :next args[index];
        };

        switch (flag) {
            .root => options.root = text,

            .port => {
                options.port = std.fmt.parseInt(u16, text, 10) catch 0;

                if (options.port == 0) {
                    exitWithUsageError("--port takes a port from 1 to 65535, not '{s}'", .{text});
                }
            },

            .threads => {
                options.workers_count = std.fmt.parseInt(usize, text, 10) catch 0;

                if (options.workers_count == 0) {
                    exitWithUsageError("--threads takes a count from 1 up, not '{s}'", .{text});
                }
            },

            .allow_host => try allowed_hosts.append(arena, text),

            .skip => try skip_globs.append(arena, text),

            // Taken above, before the value was read.
            .read_only, .runonce, .io_uring, .incremental => {},
        }
    }

    options.allowed_hosts = allowed_hosts.items;
    options.skip = skip_globs.items;

    return options;
}

fn flagNamed(name: []const u8) ?Flag {
    if (std.mem.eql(u8, name, "--root")) {
        return .root;
    }

    if (std.mem.eql(u8, name, "-p") or std.mem.eql(u8, name, "--port")) {
        return .port;
    }

    if (std.mem.eql(u8, name, "--threads")) {
        return .threads;
    }

    if (std.mem.eql(u8, name, "--allow-host")) {
        return .allow_host;
    }

    if (std.mem.eql(u8, name, "--skip")) {
        return .skip;
    }

    if (std.mem.eql(u8, name, "--read-only")) {
        return .read_only;
    }

    if (std.mem.eql(u8, name, "--runonce") or std.mem.eql(u8, name, "--noui")) {
        return .runonce;
    }

    if (std.mem.eql(u8, name, "--io-uring")) {
        return .io_uring;
    }

    if (std.mem.eql(u8, name, "--incremental")) {
        return .incremental;
    }

    return null;
}

/// `homeVariable` is the user's home directory as this platform names it,
/// or null when neither name is set.
fn homeVariable(init: std.process.Init.Minimal) ?[:0]const u8 {
    if (builtin.os.tag == .windows) {
        return platform.variable("HOME") orelse platform.variable("USERPROFILE");
    }

    return init.environ.getPosix("HOME");
}

fn homeDirectory(init: std.process.Init.Minimal) ?[:0]const u8 {
    if (builtin.os.tag == .windows) {
        return platform.variable("USERPROFILE");
    }

    return homeVariable(init);
}

fn randomBytes(buffer: []u8) bool {
    if (builtin.os.tag == .windows) {
        return platform.randomBytes(buffer);
    }

    const fd = std.posix.openat(
        std.posix.AT.FDCWD,
        "/dev/urandom",
        .{ .ACCMODE = .RDONLY, .NOCTTY = true },
        0,
    ) catch {
        return false;
    };
    defer platform.close(fd);

    var total: usize = 0;

    while (total < buffer.len) {
        const read = std.posix.read(fd, buffer[total..]) catch {
            return false;
        };

        if (read == 0) {
            return false;
        }

        total += read;
    }

    return true;
}

fn exitWithUsageError(comptime format: []const u8, args: anytype) noreturn {
    printToStderr("diskview: " ++ format ++ ".\nRun 'diskview --help' for usage.\n", args);
    std.process.exit(2);
}

// ─── The Tree ─────────────────────────────────────────────────────────────
//
// The tree has a node for every folder and for every file of
// `file_node_bytes_min` or more. A folder's smaller files share one node,
// which keeps the tree near one node per folder.

const file_node_bytes_min = 1 << 20;

const Kind = enum(u8) {
    directory,

    /// A file, or one name's share of a file with several hard links, large
    /// enough to get a node of its own.
    file,

    /// All of a folder's smaller files, as one node without a name.
    small_files,

    /// Something mounted here: another filesystem, or a folder or file shown
    /// a second time. It isn't scanned; see `Tree.isOnRootMount`.
    mount_point,

    /// A folder the scan couldn't open, or whose path is too long to open.
    unreadable,

    /// A folder the config's skip list pruned: shown, never read — the
    /// same promise a mount point makes, but by policy, not by mount.
    skipped,
};

/// A node's name follows it in memory, so a node is one allocation of 56
/// bytes plus its name, where a slice pointing to the name would take 16
/// bytes more. A node's `bytes`, `files_count` and `unreadable_count` count
/// everything at or below it, and grow while a scan runs; see `addToTotals`.
/// A folder's children form a list
/// that only the folder's worker prepends to and only the coordinator
/// changes afterwards; see `publishReplacement`.
const Node = struct {
    parent: ?*Node,
    first_child: Atomic(?*Node) = .init(null),
    next_sibling: Atomic(?*Node) = .init(null),
    bytes: Atomic(u64) = .init(0),

    /// What the page shows with the apparent-size switch on: the sizes the
    /// entries' metadata carries, holes included, added like `bytes` is.
    apparent: Atomic(u64) = .init(0),

    /// The newest write at or below this node, in Unix seconds. Every
    /// counted entry raises it as far as it goes, so it is the age the page
    /// colours by while the scan runs, with no pass at the end.
    mtime: Atomic(u32) = .init(0),

    /// The file names at or below this node. No filesystem holds anywhere
    /// near 4 billion, and the count stops there rather than wrapping.
    files_count: Atomic(u32) = .init(0),

    /// The folders at or below this node that the scan couldn't read, so
    /// the page can say where something is missing.
    unreadable_count: Atomic(u32) = .init(0),

    /// The classification tag set by `classifyTree` — a plain byte
    /// written once by the classify pass while a reader may already be
    /// walking: a torn read only yields `other` (0), which the page
    /// treats as unclassified. Not atomic on purpose; see the comment
    /// above the type.
    tag: u8 = @intFromEnum(classify.Tag.other),

    /// The path's size in the snapshot, or 0 when the snapshot doesn't have
    /// it.
    snapshot_bytes: u64 = 0,

    /// The entries a folder's listing found, at most `maxInt(u32)`. The next
    /// scan starts the biggest folders first; see `big_folder_entries_min`.
    entries_count: u32 = 0,

    name_size: u16 = 0,

    /// A folder's worker changes `.directory` to `.unreadable` when it can't
    /// open the folder.
    kind: Atomic(Kind),

    /// For an incremental rescan: the folder's own identity and write
    /// time as the scan saw them, and its own inode's bytes. A folder
    /// whose identity and time are unchanged has unchanged contents, so
    /// its measured subtree is reused without a single read.
    id_device: u32 = 0,
    id_inode: u32 = 0,
    own_mtime: u32 = 0,
    own_bytes: u64 = 0,
    own_apparent: u64 = 0,

    /// Levels below the root, for `[scan] max-depth`.
    depth: u16 = 0,

    comptime {
    // The tag byte fits the struct's existing alignment padding, so the
    // size is unchanged by classification; the identity fields cost at
    // most 32 bytes more.
    assert(@sizeOf(Node) <= 104);
    }

    /// `create` allocates a node with its name after it. A name is at most
    /// 255 bytes, and only the root's, which is the root path, is longer.
    fn create(arena: *std.heap.ArenaAllocator, fields: Node, node_name: []const u8) !*Node {
        const allocation = try arena.allocator().alignedAlloc(
            u8,
            .of(Node),
            @sizeOf(Node) + node_name.len,
        );

        const node: *Node = @ptrCast(allocation.ptr);
        node.* = fields;
        node.name_size = @intCast(node_name.len);

        @memcpy(allocation[@sizeOf(Node)..], node_name);

        return node;
    }

    fn name(node: *const Node) []const u8 {
        const allocation: [*]const u8 = @ptrCast(node);

        return allocation[@sizeOf(Node)..][0..node.name_size];
    }

    const Children = struct {
        next_child: ?*Node,

        fn next(iterator: *Children) ?*Node {
            const child = iterator.next_child orelse {
                return null;
            };
            iterator.next_child = child.next_sibling.load(.acquire);

            return child;
        }
    };

    fn children(folder: *const Node) Children {
        return .{ .next_child = folder.first_child.load(.acquire) };
    }

    fn countChildren(folder: *const Node) u32 {
        var count: u32 = 0;
        var iterator = folder.children();

        while (iterator.next()) |_| {
            count += 1;
        }

        return count;
    }

    fn findChild(folder: *const Node, child_name: []const u8) ?*Node {
        var iterator = folder.children();

        while (iterator.next()) |child| {
            if (std.mem.eql(u8, child.name(), child_name)) {
                return child;
            }
        }

        return null;
    }

    /// `findDisplayedChild` finds a child by its name as the page shows it;
    /// see `DisplayedName`.
    fn findDisplayedChild(folder: *const Node, displayed_name: []const u8) ?*Node {
        var iterator = folder.children();

        while (iterator.next()) |child| {
            if (DisplayedName.eql(child.name(), displayed_name)) {
                return child;
            }
        }

        return null;
    }

    /// `nodesFromRoot` returns the nodes from the root down to this one,
    /// in memory from `allocator`.
    fn nodesFromRoot(node: *Node, allocator: std.mem.Allocator) ![]*Node {
        var nodes: std.ArrayList(*Node) = .empty;
        errdefer nodes.deinit(allocator);

        var current: ?*Node = node;

        while (current) |ancestor| : (current = ancestor.parent) {
            try nodes.append(allocator, ancestor);
        }

        std.mem.reverse(*Node, nodes.items);

        return nodes.toOwnedSlice(allocator);
    }

    /// `linkChild` makes a complete node one of this folder's children.
    /// Only the folder's worker links its children, so prepending needs no
    /// compare-and-swap.
    fn linkChild(folder: *Node, child: *Node) void {
        child.next_sibling.store(folder.first_child.load(.monotonic), .monotonic);
        folder.first_child.store(child, .release);
    }

    fn isAtOrBelow(node: *const Node, ancestor: *const Node) bool {
        var current: ?*const Node = node;

        while (current) |candidate| : (current = candidate.parent) {
            if (candidate == ancestor) {
                return true;
            }
        }

        return false;
    }
};

/// `Tree` holds the nodes, the memory they live in, and the state of the
/// scans that build them.
const Tree = struct {
    gpa: std.mem.Allocator,
    root_path: [:0]const u8,
    snapshot_path: [:0]const u8,
    workers_count: usize,
    root: Atomic(*Node),

    /// The scan stays on the root's mount; see `isOnRootMount`.
    mount: platform.Mount,

    /// What the page learns besides the tree; see `Status`.
    status: Atomic(*const Status),

    /// The entries listed by the running scan so far.
    entries_scanned: Atomic(u64) = .init(0),

    /// When the snapshot being compared with was taken, in Unix seconds, or
    /// 0 without one. It is set before the coordinator and the server start.
    snapshot_taken: i64 = 0,

    /// Whether the current tree has been through `classifyTree`: cleared
    /// whenever a new tree is published, set by the first response that
    /// classifies it.
    classified: Atomic(bool) = .init(false),

    /// A folder the page asked to scan again, which the coordinator takes
    /// and frees; a newer request replaces one it hasn't taken yet. Only the
    /// HTTP thread counts requests.
    rescan_request: Atomic(?*RescanRequest) = .init(null),

    /// Counted from any thread that asks for a rescan; see `enqueueRescan`.
    rescan_requests_count: Atomic(u64),

    /// True while a removal batch is running. `handleRemoval` claims it
    /// with a compare-and-swap, and the removal thread releases it; a
    /// second request while one runs answers "busy" instead of waiting.
    removal_active: Atomic(bool) = .init(false),

    // ── Coordinator State ──
    //
    // Only the coordinator uses these, except while `main` loads the
    // snapshot before the coordinator starts. The HTTP thread frees the
    // memory in `retired`; see `freeRetiredMemory`.

    memories: std.ArrayList(*ScanMemory) = .empty,

    /// The files the last full scan saw under fewer names than they have,
    /// for the rescans after it; see `LinkedFiles`. Rescan workers read it,
    /// and the coordinator replaces it only between scans.
    partly_hidden: std.AutoHashMapUnmanaged(Inode, PartlyHiddenFile) = .empty,

    retired: Atomic(?*ScanMemory) = .init(null),

    /// `create` sets up a tree without a root; `main` gives it the
    /// snapshot's root or an empty one before anything reads it.
    fn create(
        gpa: std.mem.Allocator,
        root_path: [:0]const u8,
        snapshot_path: [:0]const u8,
        workers_count: usize,
    ) !*Tree {
        const status = platform.statPath(root_path) orelse {
            return error.RootUnreadable;
        };

        // Versions and rescan numbers start at the time diskview started, so
        // they keep growing across restarts; see `Status.version`.
        const started_us = unixMicroseconds();

        const first_status = try gpa.create(Status);
        first_status.* = .{ .version = started_us, .rescans_taken = started_us };

        const tree = try gpa.create(Tree);
        tree.* = .{
            .gpa = gpa,
            .root_path = root_path,
            .snapshot_path = snapshot_path,
            .workers_count = workers_count,
            .root = undefined,
            .mount = .of(status),
            .status = .init(first_status),
            .rescan_requests_count = .init(started_us),
        };

        return tree;
    }

    /// `createEmptyRoot` gives the tree an empty root, which the first scan
    /// fills in place, in memory with an arena for each worker.
    fn createEmptyRoot(tree: *Tree) !void {
        const memory = try createScanMemory(tree, tree.workers_count);
        const root = try Node.create(
            &memory.arenas[0],
            .{ .parent = null, .kind = .init(.directory) },
            tree.root_path,
        );
        memory.root = root;
        tree.root = .init(root);
    }

    /// `isOnRootMount` tells whether an entry belongs to the scan, rather
    /// than being something mounted inside it: another filesystem, or on
    /// Linux, a folder or file of this one shown a second time. What tells
    /// them apart differs by platform; see `Mount.holds` in platform/.
    fn isOnRootMount(tree: *const Tree, status: platform.Status) bool {
        return tree.mount.holds(status);
    }

    /// `publishStatus` makes `status` what the page sees; see `Status`.
    /// Without memory for it, the page keeps seeing the last one.
    fn publishStatus(tree: *Tree, status: Status) void {
        const published = tree.gpa.create(Status) catch {
            return;
        };
        published.* = status;
        tree.status.store(published, .release);
    }

    /// `publishStatusWithRemoval` publishes the status with a finished
    /// removal batch added to it, so the page that polled during the work
    /// learns what became of its request.
    fn publishStatusWithRemoval(tree: *Tree, report: *const RemovalReport) void {
        var status = tree.status.load(.acquire).*;
        status.removal = report;
        status.rescans_taken = tree.rescan_requests_count.load(.monotonic);
        tree.publishStatus(status);
    }

    /// `findByPath` walks an absolute path, with names as the page shows
    /// them, down from the root and returns the deepest node it reaches, so
    /// a path whose end no longer exists lands on its nearest existing
    /// folder. A path outside the root resolves to the root.
    fn findByPath(tree: *Tree, path: []const u8) *Node {
        var node = tree.root.load(.acquire);

        // The root's path, too, is compared as the page shows it.
        const below_root = DisplayedName.cutPrefix(path, tree.root_path) orelse {
            return node;
        };

        // "/home/calvin2" only starts with the root "/home/calvin".
        const is_root_slash = std.mem.eql(u8, tree.root_path, "/");

        if (below_root.len > 0 and below_root[0] != '/' and !is_root_slash) {
            return node;
        }

        var components = std.mem.tokenizeScalar(u8, below_root, '/');

        while (components.next()) |component| {
            node = node.findDisplayedChild(component) orelse {
                break;
            };
        }

        return node;
    }

    /// `nodePath` returns a node's absolute path, from the root's path down.
    fn nodePath(tree: *Tree, allocator: std.mem.Allocator, node: *Node) ![:0]u8 {
        const nodes = try node.nodesFromRoot(allocator);
        defer allocator.free(nodes);

        var path: std.ArrayList(u8) = .empty;
        errdefer path.deinit(allocator);

        for (nodes) |step| {
            try tree.appendPathStep(allocator, &path, step);
        }

        return path.toOwnedSliceSentinel(allocator, 0);
    }

    /// `appendPathStep` extends the path of a node's parent to the node's
    /// own path. The root's path is the one the scan started from.
    fn appendPathStep(
        tree: *Tree,
        allocator: std.mem.Allocator,
        path: *std.ArrayList(u8),
        node: *Node,
    ) !void {
        if (node.parent == null) {
            path.clearRetainingCapacity();

            return path.appendSlice(allocator, tree.root_path);
        }

        if (!std.mem.endsWith(u8, path.items, "/")) {
            try path.append(allocator, '/');
        }

        try path.appendSlice(allocator, node.name());
    }
};

/// `Status` is what the page learns besides the tree itself. The
/// coordinator publishes a new one whenever any of it changes, after the
/// change to the tree it describes, so a request that loads it once reads a
/// tree at least as new as its `version`. Statuses are never freed, at a few
/// dozen bytes per scan.
const Status = struct {
    /// It changes whenever the tree the page sees changes, so a page that
    /// has the current version can skip fetching the tree again. It starts
    /// at the time diskview started, in microseconds, and only grows, so a
    /// page still open from an earlier run never has the current version.
    version: u64 = 0,

    /// A live scan changes the tree all the time, so while it runs every
    /// poll gets the tree.
    is_scan_live: bool = false,

    /// The page sees the snapshot's tree, whose nodes have no change since
    /// the snapshot, until the first scan replaces it.
    is_showing_snapshot: bool = false,

    current: ?*const ScanReport = null,
    finished: ?*const ScanReport = null,

    /// The last finished scan of the whole tree.
    finished_full: ?*const ScanReport = null,

    /// The number of the last rescan request the coordinator took; see
    /// `RescanRequest`.
    rescans_taken: u64 = 0,

    /// What became of the last removal batch; see `RemovalReport`. It stays
    /// until the next batch replaces it.
    removal: ?*const RemovalReport = null,
};

/// One path of a removal batch, and what became of it.
const RemovalEntry = struct {
    path: [:0]const u8,
    bytes: u64,
    ok: bool,

    /// Where trash put it, when `ok` and the mode was trash.
    destination: ?[:0]const u8 = null,

    /// Why it refused, when not `ok`.
    refusal: ?removal.Refusal = null,
};

/// `RemovalReport` is what the page learns about one removal batch, after
/// the removal thread finishes it. Like a scan report, it is allocated once
/// and never freed: reports are small and the scan runs long.
const RemovalReport = struct {
    pub const Mode = enum(u8) { trash, permanent };

    mode: Mode,
    entries: []RemovalEntry,
    request: u64,
    elapsed_ms: u64,

    /// The bytes the marks claimed; what trash actually returns comes only
    /// when the trash is emptied, and the page says so.
    claimed_bytes: u64,
};

/// A batch the HTTP thread received and a removal thread will carry out.
const RemovalBatch = struct {
    mode: RemovalReport.Mode,
    paths: [][:0]u8,
};

/// `RemovalBody` is what the page sends with a removal: the mode and the
/// paths it marked.
const RemovalBody = struct {
    mode: RemovalReport.Mode,
    paths: [][:0]u8,
};

/// `parseRemovalBody` reads the removal request. JSON of one fixed shape,
/// so the reader is a walk, not a library: an object with `mode`, a
/// string, and `paths`, an array of strings. Anything else refuses, which
/// is also the answer to every escape this reader doesn't carry: the page
/// builds the body with `JSON.stringify`, whose escapes for paths are
/// exactly the seven here.
///
/// The keys and the mode live in `scratch`, which dies with the request.
/// The paths live in `gpa`, because the removal thread reads them after
/// the connection is gone and the report names them after that.
fn parseRemovalBody(
    scratch: std.mem.Allocator,
    gpa: std.mem.Allocator,
    body: []const u8,
) error{ BadBody, OutOfMemory }!RemovalBody {
    var rest = skipWhitespace(body);

    rest = skipLiteral(rest, "{") catch return error.BadBody;

    var mode: ?RemovalReport.Mode = null;
    var paths: std.ArrayList([:0]u8) = .empty;

    while (true) {
        rest = skipWhitespace(rest);

        if (rest.len == 0) {
            return error.BadBody;
        }

        // The object's end, or the next key.
        if (rest[0] == '}') {
            break;
        }

        if (rest[0] == ',') {
            rest = skipWhitespace(rest[1..]);
            continue;
        }

        const key = try readJsonString(scratch, rest);
        rest = skipWhitespace(key.rest);

        rest = skipLiteral(rest, ":") catch return error.BadBody;
        rest = skipWhitespace(rest);

        if (std.mem.eql(u8, key.text, "mode")) {
            const value = try readJsonString(scratch, rest);
            rest = value.rest;

            mode = parseMode(value.text) orelse return error.BadBody;
            rest = skipWhitespace(value.rest);
        } else if (std.mem.eql(u8, key.text, "paths")) {
            rest = skipLiteral(rest, "[") catch return error.BadBody;

            while (true) {
                rest = skipWhitespace(rest);

                if (rest.len == 0) {
                    return error.BadBody;
                }

                if (rest[0] == ']') {
                    rest = rest[1..];
                    break;
                }

                if (rest[0] == ',') {
                    rest = rest[1..];
                    continue;
                }

                const path = try readJsonString(gpa, rest);
                rest = skipWhitespace(path.rest);

                try paths.append(gpa, try gpa.dupeZ(u8, path.text));
            }
        } else {
            // A key the reader doesn't know: refuse rather than guess.
            return error.BadBody;
        }
    }

    const parsed_mode = mode orelse {
        return error.BadBody;
    };

    return .{ .mode = parsed_mode, .paths = try paths.toOwnedSlice(gpa) };
}

fn skipWhitespace(body: []const u8) []const u8 {
    var rest = body;

    while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t' or rest[0] == '\n' or rest[0] == '\r')) {
        rest = rest[1..];
    }

    return rest;
}

fn skipLiteral(body: []const u8, literal: []const u8) error{BadBody}![]const u8 {
    if (!std.mem.startsWith(u8, body, literal)) {
        return error.BadBody;
    }

    return body[literal.len..];
}

/// What reading a JSON string left: its bytes, and where the body
/// continues.
const ReadJsonString = struct {
    text: []const u8,
    rest: []const u8,
};

fn readJsonString(arena: std.mem.Allocator, body: []const u8) error{ BadBody, OutOfMemory }!ReadJsonString {
    if (body.len == 0 or body[0] != '"') {
        return error.BadBody;
    }

    var text: std.ArrayList(u8) = .empty;
    var index: usize = 1;

    while (index < body.len) {
        const byte = body[index];

        if (byte == '"') {
            return .{ .text = try text.toOwnedSlice(arena), .rest = body[index + 1 ..] };
        }

        if (byte == '\\') {
            index += 1;
            if (index >= body.len) {
                return error.BadBody;
            }

            switch (body[index]) {
                '"' => try text.append(arena, '"'),
                '\\' => try text.append(arena, '\\'),
                '/' => try text.append(arena, '/'),
                'b' => try text.append(arena, 8),
                'f' => try text.append(arena, 12),
                'n' => try text.append(arena, '\n'),
                'r' => try text.append(arena, '\r'),
                't' => try text.append(arena, '\t'),

                'u' => {
                    // Four hex digits, one Basic Multilingual Plane
                    // character. A path with a surrogate pair never comes
                    // from the page, whose names carry the replacement
                    // character already; one here refuses.
                    if (index + 4 >= body.len) {
                        return error.BadBody;
                    }

                    const code = std.fmt.parseInt(u21, body[index + 1 .. index + 5], 16) catch {
                        return error.BadBody;
                    };

                    if (code >= 0xD800 and code <= 0xDFFF) {
                        return error.BadBody;
                    }

                    var encoded: [4]u8 = undefined;
                    const length = std.unicode.utf8Encode(code, &encoded) catch {
                        return error.BadBody;
                    };

                    try text.appendSlice(arena, encoded[0..length]);
                    index += 4;
                },

                else => return error.BadBody,
            }

            index += 1;

            continue;
        }

        try text.append(arena, byte);
        index += 1;
    }

    return error.BadBody;
}

fn parseMode(name: []const u8) ?RemovalReport.Mode {
    if (std.mem.eql(u8, name, "trash")) {
        return .trash;
    }

    if (std.mem.eql(u8, name, "permanent")) {
        return .permanent;
    }

    return null;
}

/// `enqueueRescan` asks the coordinator to scan `path` again, the way the
/// page's rescan does. It runs on any thread; the count is atomic so a
/// removal thread and the HTTP thread can both ask.
fn enqueueRescan(tree: *Tree, path: []const u8) !u64 {
    const number = tree.rescan_requests_count.fetchAdd(1, .monotonic) + 1;

    const rescan_request = try tree.gpa.create(RescanRequest);
    rescan_request.* = .{
        .number = number,
        .path = try tree.gpa.dupeZ(u8, path),
    };

    if (tree.rescan_request.swap(rescan_request, .acq_rel)) |earlier| {
        earlier.destroy(tree.gpa);
    }

    idle_wakeup.signal();

    return number;
}

/// `subtreeHoldsMountPoint` tells whether a node or anything under it is a
/// mount point, from what the tree saw. A removal refuses rather than
/// reach into another filesystem.
fn subtreeHoldsMountPoint(node: *Node) bool {
    var iterator = node.children();

    while (iterator.next()) |child| {
        if (child.kind.load(.monotonic) == .mount_point) {
            return true;
        }

        if (subtreeHoldsMountPoint(child)) {
            return true;
        }
    }

    return false;
}

/// `runRemovals` carries out one batch on its own thread: the HTTP thread
/// goes on answering while files move, and the report lands in the status
/// the page polls. Only one batch runs at a time; `handleRemoval` claimed
/// `tree.removal_active` before spawning this, and it is released here.
/// `ThreadCall` is what a spawned thread runs. Every thread in diskview
/// goes through `threadMain`, because `std.Thread.spawn` stamps its own
/// start-up code — about 7 KB — for every distinct entry function, and
/// one entry keeps one copy.
const ThreadCall = union(enum) {
    coordinator: *Tree,
    removal: struct { server: Server, batch: RemovalBatch },
    worker: struct { scan: *Scan, index: usize },
};

fn threadMain(call: *ThreadCall) void {
    switch (call.*) {
        .coordinator => |tree| coordinate(tree),
        .removal => |job| runRemovals(job.server, job.batch),
        .worker => |job| Scan.work(job.scan, job.index),
    }
}

/// `spawnThread` starts `call` on a thread with `stack_size` of stack.
/// The call lives as long as the thread: threads here detach, so it is
/// never freed, as the thread's own start-up state never was.
fn spawnThread(stack_size: usize, call: ThreadCall) std.Thread.SpawnError!std.Thread {
    const held = std.heap.page_allocator.create(ThreadCall) catch {
        return error.OutOfMemory;
    };
    held.* = call;

    return std.Thread.spawn(.{ .stack_size = stack_size }, threadMain, .{held});
}

fn runRemovals(server: Server, batch: RemovalBatch) void {
    const tree = server.tree;
    const start = unixMicroseconds();

    defer tree.removal_active.store(false, .release);

    const entries = tree.gpa.alloc(RemovalEntry, batch.paths.len) catch {
        return;
    };

    var claimed_bytes: u64 = 0;
    var removed: std.ArrayList([]const u8) = .empty;

    for (batch.paths, entries) |path, *entry| {
        entry.* = .{ .path = path, .bytes = 0, .ok = false };

        // The path resolves to a node whose own path matches; `findByPath`
        // lands on the nearest existing folder when the end is gone, and
        // the comparison below catches that as a refusal.
        const node = tree.findByPath(path);

        const resolved = tree.nodePath(tree.gpa, node) catch {
            entry.refusal = .gone_from_disk;
            continue;
        };
        if (!std.mem.eql(u8, resolved, path)) {
            entry.refusal = .gone_from_disk;
            continue;
        }

        const kind = node.kind.load(.monotonic);
        const is_directory = kind == .directory;
        const holds_mount = is_directory and subtreeHoldsMountPoint(node);

        if (guardRefuses(server.guard, path, is_directory, holds_mount)) |refusal| {
            entry.refusal = refusal;
            continue;
        }

        var refusal: ?removal.Refusal = null;

        switch (batch.mode) {
            .trash => {
                const destination = removal.moveToTrash(tree.gpa, server.guard, path, &refusal) catch {
                    entry.refusal = refusal orelse .move_failed;
                    continue;
                };
                entry.destination = destination;
            },

            .permanent => {
                removal.deletePermanently(tree.gpa, server.guard, path, &refusal) catch {
                    entry.refusal = refusal orelse .move_failed;
                    continue;
                };
            },
        }

        entry.ok = true;
        entry.bytes = node.bytes.load(.monotonic);
        claimed_bytes += entry.bytes;
        removed.append(tree.gpa, resolved) catch {};
    }

    const report = tree.gpa.create(RemovalReport) catch {
        return;
    };
    report.* = .{
        .mode = batch.mode,
        .entries = entries,
        .request = 0,
        .elapsed_ms = @intCast(@divTrunc(unixMicroseconds() - start, 1000)),
        .claimed_bytes = claimed_bytes,
    };

    tree.publishStatusWithRemoval(report);

    // A rescan of the shallowest parent the removals share brings the tree
    // back in line with the disk; removals in one batch usually share one.
    var common_parent: ?[]const u8 = null;
    for (removed.items) |path| {
        const parent = parentPath(path) orelse continue;

        common_parent = if (common_parent) |current|
            commonAncestor(current, parent) orelse common_parent
        else
            parent;
    }

    if (common_parent) |path| {
        _ = enqueueRescan(tree, path) catch {};
    }
}

/// `guardRefuses` runs the guard rules for one path.
fn guardRefuses(
    guard: *const removal.Guard,
    path: [:0]const u8,
    is_directory: bool,
    holds_mount: bool,
) ?removal.Refusal {
    return guard.check(path, is_directory, holds_mount) orelse
        guard.checkOnDisk(path, null);
}

/// `parentPath` is the path without its last component, or null for `/`.
fn parentPath(path: []const u8) ?[]const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return null;

    if (slash == 0) {
        return null;
    }

    return path[0..slash];
}

/// `commonAncestor` is the longest path that is a component-boundary prefix
/// of both, or null when they only share `/`.
fn commonAncestor(first: []const u8, second: []const u8) ?[]const u8 {
    var shared: usize = 0;
    var best: ?usize = null;

    const max = @min(first.len, second.len);

    for (0..max) |index| {
        if (first[index] != second[index]) {
            break;
        }

        if (first[index] == '/') {
            shared = index;
            best = index;
        }
    }

    if (best == null) {
        return null;
    }

    return first[0..best.?];
}

/// A file, by its filesystem and inode number, whatever its names.
const Inode = struct {
    device: u64,
    number: u64,

    fn of(status: platform.Status) Inode {
        return .{ .device = status.device, .number = status.inode };
    }
};

/// `PartlyHiddenFile` is a file with `hidden_count` names the full scan
/// couldn't see. The name whose key is `chosen_key` counts their shares; see
/// `LinkedFiles`. A rescan can't see those names either, so the count holds
/// while the file gains or loses names it can see.
const PartlyHiddenFile = struct {
    hidden_count: u32,
    chosen_key: u64,
};

/// `TotalsChange` is a change to a node's totals. `bytes` and `apparent`
/// wrap around, so adding `new -% old` subtracts when a total shrank; the
/// counts are signed and stop at 0 and at `maxInt(u32)`. `mtime` only ever
/// rises: every ancestor takes the newest write counted beneath it.
const TotalsChange = struct {
    bytes: u64 = 0,
    apparent: u64 = 0,
    mtime: u32 = 0,
    files_count: i64 = 0,
    unreadable_count: i64 = 0,
};

/// `addToTotals` applies a change to the totals of `start` and every folder
/// above it.
fn addToTotals(start: ?*Node, change: TotalsChange) void {
    var node = start;

    while (node) |current| : (node = current.parent) {
        if (change.bytes != 0) {
            _ = current.bytes.fetchAdd(change.bytes, .monotonic);
        }

        if (change.apparent != 0) {
            _ = current.apparent.fetchAdd(change.apparent, .monotonic);
        }

        if (change.mtime != 0) {
            fetchMaxU32(&current.mtime, change.mtime);
        }

        addSaturating(&current.files_count, change.files_count);
        addSaturating(&current.unreadable_count, change.unreadable_count);
    }
}

/// `fetchMaxU32` raises an atomic to at least `change`, however several
/// workers race it.
fn fetchMaxU32(counter: *Atomic(u32), change: u32) void {
    var current = counter.load(.monotonic);

    while (current < change) {
        current = counter.cmpxchgWeak(
            current,
            change,
            .monotonic,
            .monotonic,
        ) orelse {
            return;
        };
    }
}

fn addSaturating(counter: *Atomic(u32), change: i64) void {
    if (change == 0) {
        return;
    }

    var current = counter.load(.monotonic);

    while (true) {
        const next = std.math.lossyCast(u32, @as(i64, current) + change);
        current = counter.cmpxchgWeak(
            current,
            next,
            .monotonic,
            .monotonic,
        ) orelse {
            return;
        };
    }
}

fn countDifference(new: *const Atomic(u32), old: *const Atomic(u32)) i64 {
    return @as(i64, new.load(.monotonic)) - old.load(.monotonic);
}

/// `DisplayedName` is a name as the page shows it. JSON strings are UTF-8
/// and names are bytes, so every byte that isn't part of a valid UTF-8
/// sequence is shown as U+FFFD. The page sends such names back in paths,
/// which are compared in this form; two names that differ only in those
/// bytes look alike to the page.
const DisplayedName = struct {
    const replacement = &std.unicode.replacement_character_utf8;

    const Unit = struct {
        bytes: []const u8,
        is_valid: bool,
    };

    fn eql(name: []const u8, displayed: []const u8) bool {
        const rest = cutPrefix(displayed, name) orelse {
            return false;
        };

        return rest.len == 0;
    }

    /// `cutPrefix` returns what follows `name`, as the page shows it, in
    /// `displayed`, or null when `displayed` doesn't start with it.
    fn cutPrefix(displayed: []const u8, name: []const u8) ?[]const u8 {
        var name_index: usize = 0;
        var displayed_rest = displayed;

        while (nextUnit(name, &name_index)) |unit| {
            const shown = if (unit.is_valid) unit.bytes else replacement;
            displayed_rest = std.mem.cutPrefix(u8, displayed_rest, shown) orelse {
                return null;
            };
        }

        return displayed_rest;
    }

    /// `nextUnit` returns the next valid UTF-8 sequence, or the next byte
    /// that starts none, and advances `index` past it.
    fn nextUnit(name: []const u8, index: *usize) ?Unit {
        if (index.* >= name.len) {
            return null;
        }

        const start = index.*;
        const sequence_size = std.unicode.utf8ByteSequenceLength(name[start]) catch 0;

        if (sequence_size > 0 and start + sequence_size <= name.len) {
            const sequence = name[start .. start + sequence_size];
            if (sequence_size == 1 or std.unicode.utf8ValidateSlice(sequence)) {
                index.* += sequence_size;

                return .{ .bytes = sequence, .is_valid = true };
            }
        }

        index.* += 1;

        return .{ .bytes = name[start .. start + 1], .is_valid = false };
    }
};

// ─── Memory ───────────────────────────────────────────────────────────────
//
// A scan's nodes live in its `ScanMemory` until the folder it scanned leaves
// the tree. Every node a scan creates is at or below that folder, and a
// replaced folder leaves the tree with everything below it, so the memory
// still has nodes in the tree exactly while its `root` does. Retired memory
// can still be read by an HTTP request that started before the folder was
// replaced, so the HTTP thread frees it, between requests.

/// `ScanMemory` holds the nodes of one scan, the snapshot or the empty
/// root, in one arena per worker that creates nodes.
const ScanMemory = struct {
    arenas: []std.heap.ArenaAllocator,
    root: *Node = undefined,
    next_retired: ?*ScanMemory = null,
};

/// `createScanMemory` adds a memory with `arenas_count` arenas to
/// `Tree.memories`. The caller sets its root.
fn createScanMemory(tree: *Tree, arenas_count: usize) !*ScanMemory {
    const arenas = try tree.gpa.alloc(std.heap.ArenaAllocator, arenas_count);
    errdefer tree.gpa.free(arenas);

    for (arenas) |*arena| {
        arena.* = .init(std.heap.page_allocator);
    }

    const memory = try tree.gpa.create(ScanMemory);
    errdefer tree.gpa.destroy(memory);

    memory.* = .{ .arenas = arenas };
    try tree.memories.append(tree.gpa, memory);

    return memory;
}

/// `discardScanMemory` removes and frees memory that no reader has seen:
/// a staged scan's, before it took any folder's place.
fn discardScanMemory(tree: *Tree, memory: *ScanMemory) void {
    const index = std.mem.findScalar(*ScanMemory, tree.memories.items, memory) orelse {
        unreachable;
    };
    _ = tree.memories.swapRemove(index);

    destroyScanMemory(tree.gpa, memory);
}

fn destroyScanMemory(gpa: std.mem.Allocator, memory: *ScanMemory) void {
    for (memory.arenas) |*arena| {
        arena.deinit();
    }

    gpa.free(memory.arenas);
    gpa.destroy(memory);
}

/// `retireReplaced` retires the memory of every scan whose folder left the
/// tree with `old`. The coordinator calls it after `old` was replaced; `old`
/// keeps its parent, so a folder below it still leads up through it.
///
/// The HTTP thread may free retired memory as soon as it sees it, and
/// checking a memory walks up through the nodes of the memories above it,
/// so the memories are retired together, once every one has been checked.
fn retireReplaced(tree: *Tree, old: *Node) void {
    var retired_first: ?*ScanMemory = null;
    var retired_last: ?*ScanMemory = null;
    var index: usize = 0;

    while (index < tree.memories.items.len) {
        const memory = tree.memories.items[index];
        if (!memory.root.isAtOrBelow(old)) {
            index += 1;

            continue;
        }

        _ = tree.memories.swapRemove(index);

        memory.next_retired = retired_first;
        retired_first = memory;

        if (retired_last == null) {
            retired_last = memory;
        }
    }

    const first = retired_first orelse {
        return;
    };

    const last = retired_last orelse {
        unreachable;
    };

    var head = tree.retired.load(.monotonic);

    while (true) {
        last.next_retired = head;
        head = tree.retired.cmpxchgWeak(head, first, .release, .monotonic) orelse {
            break;
        };
    }
}

/// `freeRetiredMemory` frees the memory the coordinator retired. The HTTP
/// thread calls it between requests, when it holds no node: a request that
/// started before a folder was replaced may have been reading it, and any
/// later request finds only the folder that replaced it.
fn freeRetiredMemory(tree: *Tree) void {
    var next = tree.retired.swap(null, .acquire);

    while (next) |memory| {
        next = memory.next_retired;

        destroyScanMemory(tree.gpa, memory);
    }
}

// ─── HTTP ─────────────────────────────────────────────────────────────────
//
// The server answers one request at a time on the main thread, each on its
// own connection, which is enough for one page:
//
//     GET  /                               the page
//     GET  /api/tree?path=P[&version=V]    folder P with five levels of its
//                                          contents, or only the status
//                                          while V is the tree's version
//     GET  /api/largest?path=P             the largest files below folder P
//     POST /api/rescan?path=P              scan folder P again
//
// The page names a folder by its percent-encoded path, which survives a
// restart of the server. A path that no longer exists resolves to its
// nearest existing folder, and a request without a path means the root.
//
// The server listens on 127.0.0.1 only. A website open in the same browser
// can still make the browser send requests to it, so the server answers only
// requests whose Host is a name no website can have (see `Server.isTrusted`),
// which stops a site from reading the tree by pointing its own name at this
// machine. A rescan, which changes something, also needs the page's own
// Origin when the browser sends one, so another site can't start rescans.
//
// `std.http.Server` parses each request and writes its response, through a
// `Connection` that gives it the socket.

/// The page, gzipped by build.zig, at about a quarter of its size. Every
/// browser accepts gzip, so it is always sent that way.
const index_html_gzip = @embedFile("index.html.gz");

const Server = struct {
    tree: *Tree,

    /// Further host names to trust, for a proxy with a name of its own.
    allowed_hosts: []const []const u8,

    /// The guard every removal passes, built once in `main`.
    guard: *const removal.Guard,

    /// The secret the page sends with every removal request, as a header.
    /// It is born with this run and shown only to pages the host rules
    /// trust; a request without it refuses, so a cross-site form, which
    /// can't set custom headers, can't delete either. Null when removal is
    /// off. It lives in memory `main` owns, because a server copy answers
    /// requests long after the start.
    token: ?*const [token_length]u8,

    /// `token_length` is 32 hex characters: 128 bits, enough that guessing
    /// is not a plan.
    const token_length = 32;

    /// `removalMaxBody` bounds the paths a removal request may carry: a
    /// review list of thousands of entries fits far below this.
    const removal_max_body = 4 << 20;

    /// `serve` answers requests on `socket`, from `listenLocal`, until
    /// diskview exits.
    fn serve(server: Server, socket: i32) void {
        const tree = server.tree;

        // Every connection reuses these buffers. The read buffer holds a
        // request's whole head: browsers send every cookie set for this
        // host, whichever port set it, so a head can be far larger than the
        // request needs.
        var read_buffer: [64 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        while (true) {
            freeRetiredMemory(tree);

            // Waiting at most a second for a request frees retired memory
            // soon even while no page is open.
            if (!platform.waitFor(socket, .readable, 1000)) {
                continue;
            }

            const fd = platform.accept(socket) orelse {
                continue;
            };
            defer platform.close(fd);

            var connection: Connection = .init(fd, &read_buffer, &write_buffer);

            // A response is built in an arena that lives as long as its
            // request.
            var arena: std.heap.ArenaAllocator = .init(tree.gpa);
            defer arena.deinit();

            server.handleConnection(arena.allocator(), &connection) catch {};
        }
    }

    fn handleConnection(server: Server, arena: std.mem.Allocator, connection: *Connection) !void {
        const tree = server.tree;

        // ── Read The Request ──

        var http_server: std.http.Server = .init(&connection.reader, &connection.writer);
        var request = http_server.receiveHead() catch |err| switch (err) {
            error.HttpHeadersOversize => return connection.rejectOversizeHead(),
            else => return err,
        };

        const target = request.head.target;
        const route, const query = std.mem.cutScalar(u8, target, '?') orelse .{ target, "" };

        // ── Check Who Asks ──

        const host = requestHeader(&request, "host") orelse "";

        if (!server.isTrusted(hostName(host))) {
            return respond(&request, .forbidden, "text/plain", "unknown host name\n");
        }

        if (request.head.method == .POST) {
            if (requestHeader(&request, "origin")) |origin| {
                // An origin is "scheme://host[:port]"; a sandboxed page
                // sends "null", which any site can make. The Host rules
                // can't tell this page from another site here: a site can
                // be served from an IP address, a name without dots, or a
                // Tailscale Funnel name. So the origin has to be the page's
                // own, or one that --allow-host names, for a proxy that
                // changes the Host.
                _, const origin_rest = std.mem.cutScalar(u8, origin, ':') orelse .{ "", "" };
                const origin_host = std.mem.cutPrefix(u8, origin_rest, "//") orelse "";
                const is_page_origin = std.ascii.eqlIgnoreCase(origin_host, host);

                if (!is_page_origin and !server.isAllowed(hostName(origin_host))) {
                    return respond(&request, .forbidden, "text/plain", "unknown origin\n");
                }
            }
        }

        // ── Route It ──

        if (std.mem.eql(u8, route, "/")) {
            return request.respond(index_html_gzip, .{
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
                    .{ .name = "content-encoding", .value = "gzip" },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
        }

        // The status is read before the folder, so the tree read afterwards
        // is at least as new as the status's version; see `Status`.
        const status = tree.status.load(.acquire);

        const path = if (queryValue(query, "path")) |encoded|
            std.Uri.percentDecodeInPlace(try arena.dupe(u8, encoded))
        else
            tree.root_path;

        var body: std.Io.Writer.Allocating = .init(arena);
        const out = &body.writer;

        if (std.mem.eql(u8, route, "/api/tree")) {
            var is_unchanged = false;

            if (queryValue(query, "version")) |text| {
                const known_version = std.fmt.parseInt(u64, text, 10) catch
                    std.math.maxInt(u64);
                is_unchanged = !status.is_scan_live and known_version == status.version;
            }

            // A poll that has the current version needs no folder.
            if (is_unchanged) {
                try writeStatus(tree, out, status, server.tokenHex());
                try out.writeAll(",\"unchanged\":true}");
            } else {
                try writeTreeResponse(tree, arena, out, status, tree.findByPath(path), server.tokenHex());
            }

            return respond(&request, .ok, "application/json", body.written());
        }

        // `GET /api/history[?path=P&last=N]` is the size-over-time log
        // as one document: the scans of the folder, newest last, and
        // the clean events under it. The page draws its sparkline from
        // this.
        if (std.mem.eql(u8, route, "/api/history")) {
            const history_root = if (path.len > 0) path else tree.root_path;
            const limit: usize = if (queryValue(query, "last")) |text|
                (std.fmt.parseInt(usize, text, 10) catch 60)
            else
                60;

            try writeHistoryResponse(arena, out, history_root, limit);

            return respond(&request, .ok, "application/json", body.written());
        }

        // `GET /metrics` is the Prometheus text format: what the tree
        // holds and what the last scan cost, for a monitoring stack.
        if (std.mem.eql(u8, route, "/metrics")) {
            const root = tree.root.load(.acquire);

            try out.writeAll("# TYPE diskview_root_bytes gauge\ndiskview_root_bytes ");
            try out.print("{d}\n", .{root.bytes.load(.monotonic)});
            try out.writeAll("# TYPE diskview_root_apparent_bytes gauge\ndiskview_root_apparent_bytes ");
            try out.print("{d}\n", .{root.apparent.load(.monotonic)});
            try out.writeAll("# TYPE diskview_root_files gauge\ndiskview_root_files ");
            try out.print("{d}\n", .{root.files_count.load(.monotonic)});
            try out.writeAll("# TYPE diskview_unreadable_folders gauge\ndiskview_unreadable_folders ");
            try out.print("{d}\n", .{root.unreadable_count.load(.monotonic)});
            try out.writeAll("# TYPE diskview_entries_scanned gauge\ndiskview_entries_scanned ");
            try out.print("{d}\n", .{tree.entries_scanned.load(.monotonic)});
            try out.writeAll("# TYPE diskview_scan_live gauge\ndiskview_scan_live ");
            try out.print("{d}\n", .{@intFromBool(status.is_scan_live)});

            return respond(&request, .ok, "text/plain; version=0.0.4", body.written());
        }

        const node = tree.findByPath(path);

        if (std.mem.eql(u8, route, "/api/largest")) {
            try writeLargestResponse(tree, arena, out, node);

            return respond(&request, .ok, "application/json", body.written());
        }

        if (std.mem.eql(u8, route, "/api/rescan") and request.head.method == .POST) {
            if (node.kind.load(.monotonic) != .directory) {
                return respond(&request, .conflict, "text/plain", "not a folder\n");
            }

            const number = try enqueueRescan(tree, path);

            // The page waits until the coordinator took this request, and
            // then shows the report that names it, if any.
            try out.print("{{\"request\":{d},\"path\":", .{number});
            try writeJsonString(out, try tree.nodePath(arena, node));
            try out.writeByte('}');

            return respond(&request, .accepted, "application/json", body.written());
        }

        if (std.mem.eql(u8, route, "/api/remove") and request.head.method == .POST) {
            return server.handleRemoval(arena, &request);
        }

        return respond(&request, .not_found, "text/plain", "not found\n");
    }

    /// `isTrusted` tells whether a host name can only lead to this machine
    /// by the user's own choice: an IP address, `localhost` and SSH tunnels
    /// to it, a name without dots such as a Tailscale machine name, a
    /// Tailscale MagicDNS name, or an allowed name. A website that points
    /// its own name at this machine uses a public name with dots.
    fn isTrusted(server: Server, name: []const u8) bool {
        if (name.len == 0) {
            return false;
        }

        const is_ip_address = std.mem.findNone(u8, name, "0123456789.") == null or
            std.mem.findScalar(u8, name, ':') != null;

        // A name without dots covers `localhost`.
        const is_trusted_name = std.mem.findScalar(u8, name, '.') == null or
            std.ascii.endsWithIgnoreCase(name, ".ts.net");

        return is_ip_address or is_trusted_name or server.isAllowed(name);
    }

    /// `isAllowed` tells whether `--allow-host` named this host name.
    fn isAllowed(server: Server, name: []const u8) bool {
        for (server.allowed_hosts) |allowed| {
            if (std.ascii.eqlIgnoreCase(name, allowed)) {
                return true;
            }
        }

        return false;
    }

    /// `tokenHex` is this run's removal token as text, or null when
    /// removal is off.
    fn tokenHex(server: Server) ?[]const u8 {
        const token = server.token orelse {
            return null;
        };

        return token;
    }

    /// `handleRemoval` takes a review list and carries it out. The check
    /// order matters: token first, then body, then the guards, which run
    /// again on the removal thread just before anything moves. Every
    /// refusal goes through `refuseRemoval`, so the batch claim and the
    /// answer can't drift apart.
    fn handleRemoval(server: Server, arena: std.mem.Allocator, request: *std.http.Server.Request) !void {
        const tree = server.tree;

        if (server.token == null) {
            return respond(request, .not_found, "text/plain", "not found\n");
        }

        // One batch at a time. A request that arrives while another runs
        // answers busy rather than queueing: the page shows what happened
        // and the user decides.
        if (tree.removal_active.swap(true, .acquire)) {
            return respond(request, .conflict, "text/plain", "a removal is already running\n");
        }

        // The token rides in a header, which a cross-site form cannot set
        // and a plain link cannot forge; together with the origin check at
        // the top of the routing, a website can only remove by guessing
        // 128 bits.
        const provided = requestHeader(request, "x-diskview-token") orelse
            return refuseRemoval(tree, request, .forbidden, "missing removal token\n");

        if (provided.len != Server.token_length or
            !std.crypto.timing_safe.eql(
                [Server.token_length]u8,
                provided[0..Server.token_length].*,
                server.token.?.*,
            ))
        {
            return refuseRemoval(tree, request, .forbidden, "wrong removal token\n");
        }

        var body_buffer: [16 * 1024]u8 = undefined;
        const reader = request.readerExpectNone(&body_buffer);

        // Whatever is left of the request, to a bound: a review list of
        // thousands of paths fits far below it, and more than that is an
        // attempt, not a request.
        const body = reader.allocRemaining(arena, .limited(Server.removal_max_body)) catch |err| switch (err) {
            error.StreamTooLong =>
                return refuseRemoval(tree, request, .payload_too_large, "too many paths at once\n"),
            else =>
                return refuseRemoval(tree, request, .bad_request, "unreadable body\n"),
        };

        const parsed = parseRemovalBody(arena, tree.gpa, body) catch
            return refuseRemoval(tree, request, .bad_request, "the body is not a removal request\n");

        // The parser put the paths in long-lived memory: the removal
        // thread reads them after the connection is gone, and the report
        // names them after that. They are small; like scan reports, they
        // are never freed.
        const paths = parsed.paths;

        const thread = spawnThread(
            64 << 20,
            .{ .removal = .{ .server = server, .batch = .{ .mode = parsed.mode, .paths = paths } } },
        ) catch
            return refuseRemoval(tree, request, .internal_server_error, "can't start removal\n");

        thread.detach();

        return respond(request, .accepted, "application/json", "{\"accepted\":true}\n");
    }

    /// `refuseRemoval` gives the batch claim back and answers. Refusals
    /// after the claim all land here, so the claim is never held by a
    /// request that answered no.
    fn refuseRemoval(
        tree: *Tree,
        request: *std.http.Server.Request,
        status: std.http.Status,
        comptime message: []const u8,
    ) !void {
        tree.removal_active.store(false, .release);

        return respond(request, status, "text/plain", message);
    }
};

/// `Connection` gives `std.http.Server` an accepted socket as a reader and
/// a writer. Every read and write waits for the socket at most until the
/// connection's deadline, so a client that stops sending or reading can't
/// hold up the one HTTP thread. The standard library's socket streams can't
/// do that: they treat the error a socket timeout returns as a bug.
const Connection = struct {
    fd: i32,
    deadline_ms: u64,
    reader: std.Io.Reader,
    writer: std.Io.Writer,

    const timeout_ms = 5000;

    fn init(fd: i32, read_buffer: []u8, write_buffer: []u8) Connection {
        return .{
            .fd = fd,
            .deadline_ms = monotonicMs() + timeout_ms,
            .reader = .{
                .vtable = &.{ .stream = stream, .readVec = readVec },
                .buffer = read_buffer,
                .seek = 0,
                .end = 0,
            },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = write_buffer },
        };
    }

    /// `rejectOversizeHead` answers a request whose head doesn't fit the
    /// read buffer. `std.http.Server` can't parse it, so there is no request
    /// to respond through.
    fn rejectOversizeHead(connection: *Connection) !void {
        try connection.writer.writeAll("HTTP/1.1 431 Request Header Fields Too Large\r\n" ++
            "connection: close\r\ncontent-length: 0\r\n\r\n");
        try connection.writer.flush();
    }

    /// `waitFor` waits until the socket is ready for `readiness`, and tells
    /// whether it is, rather than the deadline having passed.
    fn waitFor(connection: *Connection, readiness: platform.Readiness) bool {
        const now_ms = monotonicMs();
        if (now_ms >= connection.deadline_ms) {
            return false;
        }

        const remaining_ms = connection.deadline_ms - now_ms;

        return platform.waitFor(connection.fd, readiness, @intCast(remaining_ms));
    }

    fn stream(
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const destination = limit.slice(try writer.writableSliceGreedy(1));
        var data: [1][]u8 = .{destination};
        const read_size = try readVec(reader, &data);
        writer.advance(read_size);

        return read_size;
    }

    /// `readVec` reads into `data` and then the reader's buffer, as the
    /// standard library's socket reader does.
    fn readVec(reader: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const connection: *Connection = @alignCast(@fieldParentPtr("reader", reader));

        var vectors: [8]std.posix.iovec = undefined;
        const vectors_count, const data_size = try reader.writableVectorPosix(&vectors, data);

        if (!connection.waitFor(.readable)) {
            return error.ReadFailed;
        }

        const read_rc = platform.readv(connection.fd, vectors[0..vectors_count]) orelse {
            return error.ReadFailed;
        };

        if (read_rc == 0) {
            return error.EndOfStream;
        }

        // Bytes beyond `data` went into the buffer.
        if (read_rc > data_size) {
            reader.end += read_rc - data_size;

            return data_size;
        }

        return read_rc;
    }

    fn drain(
        writer: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const connection: *Connection = @alignCast(@fieldParentPtr("writer", writer));

        return drainTo(connection, writer, data, splat);
    }

    /// `send` writes all of `bytes`. A client that has gone away fails the
    /// write, without the SIGPIPE a write would raise.
    fn send(connection: *Connection, bytes: []const u8) std.Io.Writer.Error!void {
        var sent_size: usize = 0;

        while (sent_size < bytes.len) {
            if (!connection.waitFor(.writable)) {
                return error.WriteFailed;
            }

            sent_size += platform.send(connection.fd, bytes[sent_size..]) orelse {
                return error.WriteFailed;
            };
        }
    }
};

/// `respond` sends a whole response and closes the connection, which
/// carries only this request.
fn respond(
    request: *std.http.Server.Request,
    status: std.http.Status,
    content_type: []const u8,
    body: []const u8,
) !void {
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = content_type },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

fn requestHeader(request: *const std.http.Server.Request, header_name: []const u8) ?[]const u8 {
    var headers = request.iterateHeaders();

    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, header_name)) {
            return header.value;
        }
    }

    return null;
}

/// `RescanRequest` is a folder the page asked to scan again. Requests are
/// numbered, so the page can tell when the coordinator took its request,
/// even one it dropped for a newer one, and which report answers it. The
/// numbers start at the time diskview started, so a request a page sent to
/// an earlier run counts as taken, without a report.
const RescanRequest = struct {
    number: u64,

    /// The folder's path, with names as the page shows them.
    path: [:0]u8,

    fn destroy(request: *RescanRequest, gpa: std.mem.Allocator) void {
        gpa.free(request.path);
        gpa.destroy(request);
    }
};

/// `hostName` takes the port off "name:port", and the brackets off an IPv6
/// address, "[::1]:port".
fn hostName(host: []const u8) []const u8 {
    if (std.mem.cutPrefix(u8, host, "[")) |bracketed| {
        const address, _ = std.mem.cutScalar(u8, bracketed, ']') orelse {
            return "";
        };

        return address;
    }

    const name, _ = std.mem.cutScalar(u8, host, ':') orelse {
        return host;
    };

    return name;
}

fn queryValue(query: []const u8, key: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');

    while (pairs.next()) |pair| {
        const pair_key, const value = std.mem.cutScalar(u8, pair, '=') orelse {
            continue;
        };

        if (std.mem.eql(u8, pair_key, key)) {
            return value;
        }
    }

    return null;
}

// ─── Responses ────────────────────────────────────────────────────────────
//
// A tree response is one JSON object: the status, which the page polls for,
// then the folder's ancestors for the breadcrumbs, and the folder with five
// levels of its contents. Every level is sorted largest first.

/// The children kept per level: many where the page looks, fewer below,
/// where small boxes wouldn't show anyway. Below the first level, a child
/// also needs `deep_share_min` of the requested folder's bytes: at 1600×900
/// pixels, 0.05% is a 27-pixel square before its parents' borders. The rest
/// of a level arrives as one "more" entry with their total.
const children_kept_by_level = [_]usize{ 400, 80, 40, 20, 10 };

const deep_share_min = 0.0005;

const largest_files_count_max = 200;

const WriteError = std.Io.Writer.Error || std.mem.Allocator.Error;

fn writeTreeResponse(
    tree: *Tree,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    status: *const Status,
    folder: *Node,
    token: ?[]const u8,
) WriteError!void {
    // Tags are computed lazily once per tree version, on the first
    // response that wants them; a response racing the pass reads
    // untagged nodes, which the page treats as unclassified.
    classifyTree(tree);

    try writeStatus(tree, out, status, token);

    // ── Ancestors ──

    const nodes = try folder.nodesFromRoot(arena);
    const ancestors = nodes[0 .. nodes.len - 1];

    // Each ancestor's path extends the one above it, and the folder's path
    // extends the last.
    var path: std.ArrayList(u8) = .empty;

    try out.writeAll(",\"ancestors\":[");

    for (ancestors, 0..) |node, index| {
        if (index > 0) {
            try out.writeByte(',');
        }

        try tree.appendPathStep(arena, &path, node);
        try out.print("{{\"bytes\":{d},\"name\":", .{node.bytes.load(.monotonic)});
        try writeJsonString(out, node.name());
        try out.writeAll(",\"path\":");
        try writeJsonString(out, path.items);
        try out.writeByte('}');
    }

    try tree.appendPathStep(arena, &path, folder);

    // ── The Folder ──

    try out.writeAll("],\"path\":");
    try writeJsonString(out, path.items);

    const folder_bytes: f64 = @floatFromInt(folder.bytes.load(.monotonic));
    const tree_writer: TreeWriter = .{
        .out = out,
        .arena = arena,
        .bytes_min = @intFromFloat(folder_bytes * deep_share_min),
        .has_change = tree.snapshot_taken != 0 and !status.is_showing_snapshot,
        .classified = tree.classified.load(.acquire),
    };

    try out.writeAll(",\"node\":");
    try tree_writer.writeNode(folder, 0);
    try out.writeByte('}');
}

/// `writeStatus` opens a response object with the status, the tree's
/// total, and the disk's size.
fn writeStatus(
    tree: *Tree,
    out: *std.Io.Writer,
    status: *const Status,
    token: ?[]const u8,
) std.Io.Writer.Error!void {
    try out.print(
        "{{\"version\":{d},\"threads\":{d},\"file_node_bytes_min\":{d},\"rescans_taken\":{d}",
        .{ status.version, tree.workers_count, file_node_bytes_min, status.rescans_taken },
    );

    // The removal token rides with the status, which only pages the host
    // rules trust can ask for. Removal requests have to send it back.
    if (token) |hex| {
        try out.writeAll(",\"removal_token\":");
        try writeJsonString(out, hex);
    }

    // The tree's own root, so a page can widen the scan to the folder
    // above it, which the rescan route answers with a widening scan.
    try out.writeAll(",\"root_path\":");
    try writeJsonString(out, tree.root_path);
    try out.print(",\"total\":{d}", .{tree.root.load(.acquire).bytes.load(.monotonic)});

    if (status.current) |report| {
        try out.print(",\"scan\":{{\"entries\":{d},\"elapsed_ms\":{d},\"path\":", .{
            tree.entries_scanned.load(.monotonic),
            report.elapsedMs(),
        });
        try writeJsonString(out, report.path);

        // A live scan changes the tree without a new version, so the page
        // keeps no answers while it runs.
        if (status.is_scan_live) {
            try out.writeAll(",\"live\":true");
        }

        try out.writeByte('}');
    }

    if (status.finished) |report| {
        try out.print(
            ",\"last\":{{\"request\":{d},\"entries\":{d},\"elapsed_ms\":{d},\"before\":{d},\"after\":{d}",
            .{
                report.request,
                report.entries,
                report.elapsed_ms,
                report.bytes_before,
                report.bytes_after,
            },
        );
        try out.writeAll(",\"path\":");
        try writeJsonString(out, report.path);
        try out.writeByte('}');
    }

    if (status.finished_full) |report| {
        try out.print(",\"full\":{{\"entries\":{d},\"elapsed_ms\":{d}}}", .{
            report.entries,
            report.elapsed_ms,
        });
    }

    if (tree.snapshot_taken != 0) {
        try out.print(",\"snapshot\":{{\"taken\":{d},\"showing\":{}}}", .{
            tree.snapshot_taken,
            status.is_showing_snapshot,
        });
    }

    if (platform.diskSpace(tree.root_path)) |disk| {
        try out.print(",\"disk\":{{\"total\":{d},\"free\":{d},\"available\":{d}}}", .{
            disk.total,
            disk.free,
            disk.available,
        });
    }

    if (status.removal) |report| {
        try out.print(",\"removal\":{{\"mode\":\"{s}\",\"elapsed_ms\":{d},\"claimed_bytes\":{d},\"entries\":[", .{
            @tagName(report.mode),
            report.elapsed_ms,
            report.claimed_bytes,
        });

        for (report.entries, 0..) |entry, index| {
            if (index > 0) {
                try out.writeByte(',');
            }

            try out.writeAll("{\"path\":");
            try writeJsonString(out, entry.path);

            if (entry.ok) {
                try out.print(",\"ok\":true,\"bytes\":{d}", .{entry.bytes});

                if (entry.destination) |destination| {
                    try out.writeAll(",\"destination\":");
                    try writeJsonString(out, destination);
                }
            } else {
                try out.writeAll(",\"ok\":false,\"refused\":");
                const refusal = entry.refusal orelse removal.Refusal.gone_from_disk;
                try writeJsonString(out, refusal.text());
            }

            try out.writeByte('}');
        }

        try out.writeAll("]}");
    }
}

/// `TreeWriter` writes a folder and its contents, with what stays the same
/// for every node of one response.
const TreeWriter = struct {
    out: *std.Io.Writer,
    arena: std.mem.Allocator,

    /// Whether the tree's nodes carry classification tags; when false,
    /// no tag fields are emitted at all (the page falls back to its own
    /// name tables).
    classified: bool,

    /// Below the first level, a child needs this many bytes to be sent.
    bytes_min: u64,

    /// Nodes carry their change since the snapshot once a scan has replaced
    /// the snapshot's tree.
    has_change: bool,

    /// `writeNode` writes a node, and for a folder above the last level,
    /// its children. `level` counts from the requested folder.
    fn writeNode(writer: TreeWriter, node: *Node, level: usize) WriteError!void {
        const kind = node.kind.load(.monotonic);
        const bytes = node.bytes.load(.monotonic);
        try writer.out.print("{{\"kind\":\"{t}\",\"bytes\":{d},\"apparent\":{d},\"mtime\":{d},\"files\":{d}", .{
            kind,
            bytes,
            node.apparent.load(.monotonic),
            node.mtime.load(.monotonic),
            node.files_count.load(.monotonic),
        });

        if (writer.classified) {
            const tag = classify.Tag.fromInt(node.tag);

            try writer.out.print(",\"t\":", .{});
            try writeJsonString(writer.out, tag.name());

            if (tag.auto_cleanable()) {
                try writer.out.writeAll(",\"r\":true");
            }
        }

        const unreadable_count = node.unreadable_count.load(.monotonic);

        if (unreadable_count > 0) {
            try writer.out.print(",\"unreadable\":{d}", .{unreadable_count});
        }

        if (writer.has_change) {
            try writer.out.print(",\"change\":{d}", .{@as(i128, bytes) - node.snapshot_bytes});
        }

        try writer.out.writeAll(",\"name\":");
        try writeJsonString(writer.out, node.name());

        if (level < children_kept_by_level.len and kind == .directory) {
            try writer.writeChildren(node, level);
        }

        try writer.out.writeByte('}');
    }

    fn writeChildren(writer: TreeWriter, folder: *Node, level: usize) WriteError!void {
        // Sizes grow while a scan runs, so the children are sorted by the
        // sizes read once here.
        const Child = struct { node: *Node, bytes: u64 };
        var children: std.ArrayList(Child) = .empty;
        var iterator = folder.children();

        // Below the first level, a child smaller than `bytes_min` is never
        // sent, so it goes into the "more" entry without being sorted.
        const bytes_min = if (level > 0) writer.bytes_min else 0;
        var more_count: usize = 0;
        var more_bytes: u64 = 0;

        while (iterator.next()) |child| {
            const bytes = child.bytes.load(.monotonic);

            // Empty entries have no area. Unreadable folders and mount
            // points are kept anyway, so the page can mark them.
            const kind = child.kind.load(.monotonic);

            if (bytes == 0 and kind != .unreadable and kind != .mount_point) {
                continue;
            }

            if (bytes < bytes_min) {
                more_count += 1;
                more_bytes += bytes;

                continue;
            }

            try children.append(writer.arena, .{ .node = child, .bytes = bytes });
        }

        // Sizes and then names order the children completely, so an
        // unstable sort gives the same result as a stable one.
        sortBy(Child, children.items, struct {
            fn larger(a: Child, b: Child) bool {
                if (a.bytes != b.bytes) {
                    return a.bytes > b.bytes;
                }

                return std.mem.lessThan(u8, a.node.name(), b.node.name());
            }
        }.larger);

        const kept_count = @min(children.items.len, children_kept_by_level[level]);

        try writer.out.writeAll(",\"children\":[");

        for (children.items[0..kept_count], 0..) |child, index| {
            if (index > 0) {
                try writer.out.writeByte(',');
            }

            try writer.writeNode(child.node, level + 1);
        }

        try writer.out.writeByte(']');

        for (children.items[kept_count..]) |child| {
            more_count += 1;
            more_bytes += child.bytes;
        }

        if (more_count > 0) {
            try writer.out.print(",\"more\":{{\"count\":{d},\"bytes\":{d}}}", .{
                more_count,
                more_bytes,
            });
        }
    }
};

/// `writeLargestResponse` lists the largest files anywhere below a folder,
/// from the files big enough to have nodes of their own.
fn writeLargestResponse(
    tree: *Tree,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    folder: *Node,
) WriteError!void {
    // ── Find Them ──

    // The heap's top is the smallest file kept, which a larger one replaces.
    const Largest = std.PriorityQueue(*Node, void, struct {
        fn order(_: void, a: *Node, b: *Node) std.math.Order {
            return std.math.order(a.bytes.load(.monotonic), b.bytes.load(.monotonic));
        }
    }.order);

    var largest: Largest = .initContext({});

    var folders: std.ArrayList(*Node) = .empty;
    try folders.append(arena, folder);

    while (folders.pop()) |current| {
        var children = current.children();

        while (children.next()) |child| {
            switch (child.kind.load(.monotonic)) {
                .directory => try folders.append(arena, child),

                .file => {
                    if (largest.count() < largest_files_count_max) {
                        try largest.push(arena, child);
                    } else if (largest.peek()) |smallest| {
                        if (smallest.bytes.load(.monotonic) < child.bytes.load(.monotonic)) {
                            _ = largest.pop();
                            try largest.push(arena, child);
                        }
                    }
                },

                else => {},
            }
        }
    }

    // ── Write Them, Largest First ──

    var files: std.ArrayList(*Node) = .empty;

    while (largest.pop()) |file| {
        try files.append(arena, file);
    }

    std.mem.reverse(*Node, files.items);

    try out.writeAll("{\"files\":[");

    for (files.items, 0..) |file, index| {
        if (index > 0) {
            try out.writeByte(',');
        }

        try out.print("{{\"bytes\":{d},\"apparent\":{d},\"mtime\":{d},\"path\":", .{
            file.bytes.load(.monotonic),
            file.apparent.load(.monotonic),
            file.mtime.load(.monotonic),
        });
        try writeJsonString(out, try tree.nodePath(arena, file));
        try out.writeByte('}');
    }

    try out.writeAll("]}");
}

/// `writeJsonString` writes a name or path as a JSON string, as the page
/// shows it; see `DisplayedName`.
fn writeJsonString(out: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try out.writeByte('"');

    var index: usize = 0;

    while (DisplayedName.nextUnit(bytes, &index)) |unit| {
        if (!unit.is_valid) {
            try out.writeAll(DisplayedName.replacement);

            continue;
        }

        if (unit.bytes.len > 1) {
            try out.writeAll(unit.bytes);

            continue;
        }

        const byte = unit.bytes[0];

        switch (byte) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            0...0x1f => try out.print("\\u{x:0>4}", .{byte}),
            else => try out.writeByte(byte),
        }
    }

    try out.writeByte('"');
}

// ─── Scans ────────────────────────────────────────────────────────────────
//
// The coordinator thread runs the scans one at a time: first the full scan
// of the root, then each folder the page asks to rescan. It saves the
// snapshot once rescans have stopped for `snapshot_quiet_ms`, and before
// diskview exits; see `installExitHandlers`. In between, it sleeps on
// `idle_wakeup`.

const snapshot_quiet_ms = 5000;

/// `Wakeup` lets threads sleep until something they wait for may have
/// happened, rather than checking again and again. Idle workers wait for a
/// folder in the shared queue or for the scan's end; the coordinator waits
/// for a rescan request or for the time to save the snapshot; an exit ends
/// both waits. Each of these events calls `signal`, which changes the word
/// and wakes the sleepers, and each sleeper then checks its own condition.
///
/// A sleeper reads the word with `observe` before it checks its condition,
/// and `wait` sleeps only while the word still has that value, so an event
/// between the check and the sleep is never missed. `signal` makes the wake
/// system call only while some thread sleeps, so adding work costs a scan
/// nothing extra while every worker is busy.
const Wakeup = struct {
    word: Atomic(u32) = .init(0),
    sleepers_count: Atomic(u32) = .init(0),

    fn observe(wakeup: *const Wakeup) u32 {
        return wakeup.word.load(.seq_cst);
    }

    /// `wait` sleeps until the word is no longer `seen`, or `timeout_ns`
    /// passes when given. A signal can end it early.
    fn wait(wakeup: *Wakeup, seen: u32, timeout_ns: ?u64) void {
        // A `signal` that finds no sleepers came before this increment, so
        // it had already changed the word, and the futex returns at once.
        _ = wakeup.sleepers_count.fetchAdd(1, .seq_cst);
        defer _ = wakeup.sleepers_count.fetchSub(1, .seq_cst);

        platform.futexWait(&wakeup.word, seen, timeout_ns);
    }

    /// `signal` tells every sleeper that what it waits for may have
    /// happened. The exit handler calls it too: it only touches atomics and
    /// makes one system call.
    fn signal(wakeup: *Wakeup) void {
        _ = wakeup.word.fetchAdd(1, .seq_cst);

        if (wakeup.sleepers_count.load(.seq_cst) > 0) {
            platform.futexWakeAll(&wakeup.word);
        }
    }
};

/// The workers and the coordinator share one `Wakeup`, which the exit
/// handler can reach. One scan runs at a time, and the coordinator sleeps
/// only between scans, so a thread rarely wakes for another's event.
var idle_wakeup: Wakeup = .{};

fn coordinate(tree: *Tree) void {
    // The full scan replaces the snapshot's tree, which the page shows
    // meanwhile, or without a snapshot, fills the empty root in place.
    const mode: ScanMode = if (tree.snapshot_taken != 0) .staged else .live;
    const scan_started_ms = monotonicMs();
    const is_scanned = scanFolder(tree, tree.root.load(.acquire), tree.root_path, 0, mode, null);

    if (is_scanned) {
        recordScanHistory(tree, false, monotonicMs() - scan_started_ms);
    }

    var unsaved_since_ms: ?u64 = if (is_scanned)
        monotonicMs()
    else
        null;

    while (true) {
        // Read before the checks below, so whatever happens after them ends
        // the wait at the bottom; see `Wakeup`.
        const seen = idle_wakeup.observe();

        const signal = exit_signal.load(.acquire);

        if (signal != 0) {
            // A scan the exit interrupted was discarded, so the tree the
            // page sees is complete, unless the first scan was live; then
            // `unsaved_since_ms` is null.
            if (unsaved_since_ms != null) {
                saveSnapshot(tree) catch {};
            }

            platform.exit(@intCast(128 + signal));
        }

        // SIGHUP asks for a rescan of the root now — the daemon's
        // "refresh" signal, what logrotate and friends already send.
        if (rescan_signal.swap(false, .acq_rel)) {
            _ = enqueueRescan(tree, tree.root_path) catch {};
            idle_wakeup.signal();
        }

        if (tree.rescan_request.swap(null, .acq_rel)) |request| {
            if (rescan(tree, request)) {
                unsaved_since_ms = monotonicMs();
            }

            continue;
        }

        // Until the snapshot is saved, the wait ends when it is due.
        var timeout_ns: ?u64 = null;

        if (unsaved_since_ms) |since_ms| {
            const quiet_ms = monotonicMs() - since_ms;
            if (quiet_ms >= snapshot_quiet_ms) {
                saveSnapshot(tree) catch {};

                unsaved_since_ms = null;

                continue;
            }

            timeout_ns = (snapshot_quiet_ms - quiet_ms) * std.time.ns_per_ms;
        }

        idle_wakeup.wait(seen, timeout_ns);
    }
}

/// `rescan` scans the folder `request` names and frees the request. It
/// returns whether a scan completed.
fn rescan(tree: *Tree, request: *RescanRequest) bool {
    defer request.destroy(tree.gpa);
    // However the rescan ends, its request is taken after the scan's last
    // status is out, so the page then finds its report or knows it has none.
    defer {
        var status = tree.status.load(.monotonic).*;
        status.rescans_taken = request.number;
        tree.publishStatus(status);
    }

    // A folder deleted since the tree was scanned, or with something mounted
    // over it since, is rescanned through its nearest ancestor that is still
    // a folder on the scanned mount. That listing then leaves the folder out,
    // or shows it as a mount point, as a full scan would.
    var folder = tree.findByPath(request.path);

    var path = tree.nodePath(tree.gpa, folder) catch {
        return false;
    };
    defer tree.gpa.free(path);

    while (folder.parent) |parent| {
        if (isScannableFolder(tree, path)) {
            break;
        }

        const parent_path = tree.nodePath(tree.gpa, parent) catch {
            return false;
        };

        tree.gpa.free(path);
        path = parent_path;
        folder = parent;
    }

    if (folder.kind.load(.monotonic) != .directory) {
        return false;
    }

    // A scan of an ancestor of the measured folder widens the scan: a new
    // tree grows from the wider folder, and the folder the tree already
    // holds is grafted into it, read for nothing. Grafting saves the
    // second walk of everything already measured, which is most of a home
    // directory when the view widens to the whole disk.
    if (isProperAncestor(request.path, tree.root_path)) {
        const started_ms = monotonicMs();
        const widened = scanWidening(tree, request.path, request.number);

        if (widened) {
            recordScanHistory(tree, false, monotonicMs() - started_ms);
        }

        return widened;
    }

    return scanFolder(tree, folder, path, request.number, .staged, null);
}

/// `scanWidening` grows a fresh tree from `path`, an ancestor of what the
/// tree measures, and grafts the measured tree into it when the walk
/// reaches it. What lands replaces the tree as its root, and the tree's
/// own root path widens with it. The measured tree stays what the page
/// sees until the wider one is whole, and is retired then.
fn scanWidening(tree: *Tree, path: []const u8, request: u64) bool {
    const report = tree.gpa.create(ScanReport) catch {
        return false;
    };

    const report_path = tree.gpa.dupe(u8, path) catch {
        return false;
    };

    const memory = createScanMemory(tree, tree.workers_count) catch {
        return false;
    };

    const start_path: [:0]const u8 = tree.gpa.dupeZ(u8, path) catch {
        discardScanMemory(tree, memory);

        return false;
    };

    const start = Node.create(&memory.arenas[0], .{
        .parent = null,
        .kind = .init(.directory),
    }, path) catch {
        discardScanMemory(tree, memory);

        return false;
    };
    memory.root = start;

    report.* = .{
        .request = request,
        .path = report_path,
        .started_ms = monotonicMs(),
        .bytes_before = 0,
    };

    var status = tree.status.load(.monotonic).*;
    status.current = report;
    status.is_scan_live = false;
    tree.publishStatus(status);

    tree.entries_scanned.store(0, .monotonic);

    const is_complete = runScan(tree, start, null, start_path, memory, true, tree.root_path);

    status = tree.status.load(.monotonic).*;
    status.current = null;
    status.is_scan_live = false;

    if (!is_complete) {
        discardScanMemory(tree, memory);
        tree.publishStatus(status);

        return false;
    }

    status.finished = report;
    status.finished_full = report;
    tree.publishStatus(status);

    // The wider path is the tree's own from here on: the snapshot it
    // saves, the disk the meter reads and the folder a new scan starts
    // from all follow it.
    const wider_path: [:0]const u8 = tree.gpa.dupeZ(u8, path) catch {
        return true;
    };
    tree.root_path = wider_path;

    publishReplacement(tree, tree.root.load(.acquire), start);

    return true;
}

/// `isProperAncestor` tells whether `path` is above `child` in the tree of
/// paths, and not the child itself: `/a` is a proper ancestor of `/a/b`,
/// and of nothing else.
fn isProperAncestor(path: []const u8, child: []const u8) bool {
    if (path.len >= child.len) {
        return false;
    }

    return std.mem.startsWith(u8, child, path) and
        (path[path.len - 1] == '/' or child[path.len] == '/');
}

/// `isScannableFolder` tells whether `path` is a folder on the scanned mount.
/// It reads the entry as the workers do, so it mounts nothing on the way.
fn isScannableFolder(tree: *const Tree, path: [:0]const u8) bool {
    const status = platform.statAsEntry(path) orelse {
        return false;
    };

    return status.is_folder and tree.isOnRootMount(status);
}

fn isDirOnDisk(path: [:0]const u8) bool {
    const status = platform.statPath(path) orelse {
        return false;
    };

    return status.is_folder;
}

const ScanMode = enum { live, staged };

/// `scanFolder` scans `folder` at `path` and everything below it, for the
/// rescan request numbered `request` (0 for the full scan). It returns
/// whether the scan completed.
///
/// A staged scan builds a new folder without a parent: the page keeps
/// showing `folder`, and the new folder's growing sizes stay inside it
/// until it takes the old one's place, when the scan is done. A scan that
/// fails or is interrupted by an exit is discarded. A live scan fills
/// `folder` in place, the empty root, and the page watches it grow; only
/// the first scan without a snapshot is live.
fn scanFolder(tree: *Tree, folder: *Node, path: [:0]const u8, request: u64, mode: ScanMode, graft_at: ?[:0]const u8) bool {
    // ── Prepare ──

    const report = tree.gpa.create(ScanReport) catch {
        return false;
    };

    const report_path = tree.gpa.dupe(u8, path) catch {
        return false;
    };

    const prepared = prepareScan(tree, folder, mode) orelse {
        return false;
    };

    report.* = .{
        .request = request,
        .path = report_path,
        .started_ms = monotonicMs(),
        .bytes_before = folder.bytes.load(.monotonic),
    };

    tree.entries_scanned.store(0, .monotonic);

    var status = tree.status.load(.monotonic).*;
    status.current = report;
    status.is_scan_live = mode == .live;
    tree.publishStatus(status);

    // ── Scan ──

    // A scan of the tree's root is full: it sees every name a file has
    // below the root, unless a folder hides some; see `LinkedFiles`. A
    // staged scan compares what it finds with the folder it replaces.
    const is_full = folder.parent == null;
    const predecessor: ?*Node = if (mode == .staged) folder else null;

    const memory = prepared.memory;
    const start = prepared.start;
    const is_complete = runScan(tree, start, predecessor, path, memory, is_full, graft_at);

    // ── Put It In Place ──

    // Whether or not the scan completed, it is over for the page.
    status = tree.status.load(.monotonic).*;
    status.current = null;
    status.is_scan_live = false;

    if (!is_complete) {
        if (mode == .staged) {
            discardScanMemory(tree, memory);
        }

        tree.publishStatus(status);

        return false;
    }

    if (mode == .staged) {
        // The folders above change by the difference between the old and
        // new totals.
        addToTotals(folder.parent, .{
            .bytes = start.bytes.load(.monotonic) -% folder.bytes.load(.monotonic),
            .files_count = countDifference(&start.files_count, &folder.files_count),
            .unreadable_count = countDifference(&start.unreadable_count, &folder.unreadable_count),
        });

        publishReplacement(tree, folder, start);
    }

    // The finished report is a new one, so a reader never sees a report
    // change.
    if (tree.gpa.create(ScanReport)) |finished| {
        finished.* = report.*;
        finished.entries = tree.entries_scanned.load(.monotonic);
        finished.elapsed_ms = report.elapsedMs();
        finished.bytes_after = start.bytes.load(.monotonic);
        status.finished = finished;

        if (is_full) {
            status.finished_full = finished;
        }
    } else |_| {}

    status.version += 1;
    status.is_showing_snapshot = false;
    tree.publishStatus(status);

    return true;
}

const PreparedScan = struct { memory: *ScanMemory, start: *Node };

/// `prepareScan` picks a scan's memory and the node it fills. A live scan
/// fills the empty root in its memory, the only one, which has an arena for
/// each worker; see `Tree.createEmptyRoot`. A staged scan builds a new
/// folder in new memory.
fn prepareScan(tree: *Tree, folder: *Node, mode: ScanMode) ?PreparedScan {
    switch (mode) {
        .live => {
            const memory = tree.memories.items[0];
            assert(tree.memories.items.len == 1 and memory.root == folder);

            return .{ .memory = memory, .start = folder };
        },

        .staged => {
            const memory = createScanMemory(tree, tree.workers_count) catch {
                return null;
            };

            const start = Node.create(&memory.arenas[0], .{
                .parent = null,
                .snapshot_bytes = folder.snapshot_bytes,
                .kind = .init(.directory),
            }, folder.name()) catch {
                discardScanMemory(tree, memory);

                return null;
            };
            memory.root = start;

            return .{ .memory = memory, .start = start };
        },
    }
}

/// `publishReplacement` puts `fresh` in `old`'s place, as the root or in its
/// parent's list of children, and retires the memory that only `old` and
/// what is below it still used. A reader already past the link keeps
/// reading `old` until the HTTP thread frees it between requests.
fn publishReplacement(tree: *Tree, old: *Node, fresh: *Node) void {
    fresh.parent = old.parent;
    fresh.next_sibling.store(old.next_sibling.load(.monotonic), .monotonic);

    if (old.parent) |parent| {
        var link = &parent.first_child;

        while (link.load(.monotonic)) |child| {
            if (child == old) {
                break;
            }

            link = &child.next_sibling;
        }

        link.store(fresh, .release);
    } else {
        tree.root.store(fresh, .release);
    }

    retireReplaced(tree, old);
}

/// `ScanReport` describes one scan to the page: the folder, its size before
/// the scan, and once the scan is finished, how many entries it listed, how
/// long it took and the folder's new size. A report never changes after it
/// is published, so the page reads it without a lock. Reports are never
/// freed, at a few hundred bytes per scan.
const ScanReport = struct {
    /// The rescan request this scan answers, or 0 for the full scan.
    request: u64,

    path: []const u8,
    started_ms: u64,
    bytes_before: u64,
    entries: u64 = 0,
    elapsed_ms: u64 = 0,
    bytes_after: u64 = 0,

    fn elapsedMs(report: *const ScanReport) u64 {
        return monotonicMs() - report.started_ms;
    }
};

/// `runScan` lists the folder `start` at `path`, and everything below it,
/// with every worker, comparing it with `predecessor`, the same folder in
/// the tree it replaces. It returns whether the whole folder was listed:
/// not when the workers couldn't start, or an exit interrupted them.
fn runScan(
    tree: *Tree,
    start: *Node,
    predecessor: ?*Node,
    path: [:0]const u8,
    memory: *ScanMemory,
    is_full: bool,
    graft_at: ?[:0]const u8,
) bool {
    var scan: Scan = .{
        .tree = tree,
        .memory = memory,
        .start = start,
        .start_path = path,
        .is_full = is_full,
        .graft_at = graft_at,
    };
    defer scan.deinit();

    // A folder's own inode blocks count toward it. Workers count them for
    // the folders they find, and this counts them for the start.
    if (platform.statPath(path)) |status| {
        start.bytes.store(status.bytes, .monotonic);
    }

    _ = scan.queue.outstanding.fetchAdd(1, .monotonic);

    scan.queue.push(&.{.{ .folder = start, .predecessor = predecessor }}) catch {
        return false;
    };

    const threads = tree.gpa.alloc(std.Thread, tree.workers_count) catch {
        return false;
    };
    defer tree.gpa.free(threads);

    var spawned_count: usize = 0;

    for (threads, 0..) |*thread, worker_index| {
        thread.* = spawnThread(8 << 20, .{ .worker = .{ .scan = &scan, .index = worker_index } }) catch {
            break;
        };
        spawned_count += 1;
    }

    for (threads[0..spawned_count]) |thread| {
        thread.join();
    }

    const is_complete = spawned_count > 0 and exit_signal.load(.acquire) == 0;

    if (is_complete and is_full) {
        const partly_hidden = scan.linked_files.creditHiddenNames(tree.gpa);
        tree.partly_hidden.deinit(tree.gpa);
        tree.partly_hidden = partly_hidden;
    }

    return is_complete;
}

// ─── Exiting ──────────────────────────────────────────────────────────────
//
// SIGINT and SIGTERM ask diskview to exit. The handler only records the
// signal and wakes the threads sleeping on `idle_wakeup`: the workers stop
// listing, and the coordinator discards an interrupted scan, saves a snapshot that has fallen behind the tree, and
// exits. A second signal exits at once, in case that takes too long. Either
// way the exit status is 128 plus the signal's number, as a shell reports
// a program a signal stopped.

/// The signal that asked diskview to exit, or 0.
var exit_signal: Atomic(u32) = .init(0);

fn installExitHandlers() void {
    if (builtin.os.tag == .windows) {
        // A console close or Ctrl-C arrives here, not as a signal; the
        // handler records it the same way and the coordinator exits.
        _ = set_console_ctrl_handler(onConsoleEvent, 1);

        return;
    }

    // Restarting interrupted system calls keeps a signal from failing the
    // request being read or written.
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onExitSignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);

    // SIGHUP only asks for a rescan; see `rescan_signal`.
    const reload: std.posix.Sigaction = .{
        .handler = .{ .handler = onRescanSignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.HUP, &reload, null);
}

/// Set by SIGHUP; the coordinator answers it with a rescan of the root.
var rescan_signal = Atomic(bool).init(false);

fn onRescanSignal(_: std.posix.SIG) callconv(.c) void {
    rescan_signal.store(true, .release);
    idle_wakeup.signal();
}

/// `notifySystemd` tells a systemd unit of Type=notify that the server
/// is ready. It writes READY=1 to the socket systemd put in
/// $NOTIFY_SOCKET, and is a no-op without one.
fn notifySystemd(init: std.process.Init.Minimal) void {
    const socket_path = envPosix(init, "NOTIFY_SOCKET") orelse {
        return;
    };

    if (socket_path.len == 0 or socket_path[0] != '/') {
        return;
    }

    _ = platform.notifySocket(socket_path.ptr, "READY=1");
}

const set_console_ctrl_handler: *const fn (
    handler: *const fn (event: u32) callconv(.c) i32,
    add: i32,
) callconv(.c) i32 = @extern(*const fn (
    handler: *const fn (event: u32) callconv(.c) i32,
    add: i32,
) callconv(.c) i32, .{ .name = "SetConsoleCtrlHandler", .library_name = "kernel32" });

fn onConsoleEvent(event: u32) callconv(.c) i32 {
    // Ctrl-C, console close, shutdown, logoff: all of them ask to stop.
    _ = event;
    if (exit_signal.swap(2, .acq_rel) != 0) {
        platform.exit(130);
    }

    idle_wakeup.signal();

    return 1;
}

fn onExitSignal(signal: std.posix.SIG) callconv(.c) void {
    const number: u32 = @intFromEnum(signal);

    if (exit_signal.swap(number, .acq_rel) != 0) {
        platform.exit(@intCast(128 + number));
    }

    idle_wakeup.signal();
}

// ─── Headless ─────────────────────────────────────────────────────────────
//
// `--runonce` scans once, answers on stdout, and exits. No port is taken,
// no snapshot is saved, no removal exists: the same scan engine the UI
// uses, with a terminal for a front end.

/// `runOnce` scans `root_path` synchronously and prints what it found.
/// With the cache asked for, the snapshot of the last scan answers
/// instead — nothing in the answer names the snapshot, so a script gets
/// the same shape either way — and a fresh scan saves one for the next.
fn runOnce(arena: std.mem.Allocator, root_path: [:0]const u8, snapshot_path: [:0]const u8, options: Options) !void {
    // history recording uses app_paths/app_settings set in `main`.
    installExitHandlers();

    const started_ms = monotonicMs();

    const gpa = std.heap.smp_allocator;
    const tree = try Tree.create(gpa, root_path, snapshot_path, options.workers_count);

    var cached = false;

    // The last scan's tree is what an incremental scan reuses; with
    // `=cache` it is the answer itself.
    var previous: ?*Node = null;

    if (options.runonce_cache or options.incremental) {
        if (loadSnapshot(tree)) {
            if (options.runonce_cache) {
                cached = true;
            }
            previous = tree.root.load(.acquire);
        } else |_| {
            // No snapshot, or one this build can't read: a fresh scan is
            // the answer either way.
        }
    }

    if (!cached) {
        try tree.createEmptyRoot();

        const memory = tree.memories.items[tree.memories.items.len - 1];
        const is_complete = runScan(tree, memory.root, previous, root_path, memory, true, null);

        if (!is_complete) {
            exitWithError("the scan was interrupted", .{});
        }

        // A fresh scan saves its snapshot, so the next cached run of the
        // same folder starts where this one ended.
        saveSnapshot(tree) catch {};
    }

    const elapsed_ms = monotonicMs() - started_ms;

    recordScanHistory(tree, cached, elapsed_ms);

    var body: std.Io.Writer.Allocating = .init(arena);
    const out = &body.writer;

    if (options.runonce_json) {
        try writeHeadlessJson(out, tree, arena, root_path, elapsed_ms, options.workers_count, cached);
    } else {
        try writeHeadlessSummary(out, tree, arena, root_path, elapsed_ms, options.workers_count, cached);
    }

    try writeAll(1, body.written());
}

/// One entry of the summary tables: what it is called and how much it
/// holds.
const HeadlessRow = struct {
    name: []const u8,
    bytes: u64,
    files: u64,
    node: ?*Node = null,
    is_dir: bool = false,
};

/// `rowsByBytes` sorts largest first.
fn rowsByBytes(first: HeadlessRow, second: HeadlessRow) bool {
    return first.bytes > second.bytes;
}

/// `sortBy` orders `items` so that `before(a, b)` holds for each
/// neighbour, with `before` meaning "comes first". Insertion sort up to
/// 48 items — nearly every folder there is — and a heapsort beyond,
/// deterministic both ways. Each `std.mem.sort` over a new element type
/// stamps a pdqsort of about 12 KB into the release binary; this costs a
/// few hundred bytes per type, and nothing here sorts enough to miss
/// the difference.
fn sortBy(comptime T: type, items: []T, comptime before: fn (T, T) bool) void {
    if (items.len < 2) {
        return;
    }

    if (items.len <= 48) {
        var index: usize = 1;
        while (index < items.len) : (index += 1) {
            const item = items[index];
            var at = index;
            while (at > 0 and before(item, items[at - 1])) : (at -= 1) {
                items[at] = items[at - 1];
            }
            items[at] = item;
        }

        return;
    }

    // A heap whose root comes last: sift it up from the leaves, then
    // move each root to its place at the end.
    var root: usize = items.len / 2;
    while (root > 0) {
        root -= 1;
        siftDown(T, items, root, items.len, before);
    }

    var end = items.len;
    while (end > 1) {
        end -= 1;
        std.mem.swap(T, &items[0], &items[end]);
        siftDown(T, items, 0, end, before);
    }
}

fn siftDown(
    comptime T: type,
    items: []T,
    start: usize,
    end: usize,
    comptime before: fn (T, T) bool,
) void {
    var root = start;

    while (true) {
        var child = root * 2 + 1;
        if (child >= end) {
            return;
        }

        if (child + 1 < end and before(items[child], items[child + 1])) {
            child += 1;
        }

        if (!before(items[root], items[child])) {
            return;
        }

        std.mem.swap(T, &items[root], &items[child]);
        root = child;
    }
}

test "sortBy orders descending and is deterministic" {
    var small: [10]u64 = undefined;
    for (&small, 0..) |*slot, index| {
        slot.* = @intCast((index * 7919) % 17);
    }
    sortBy(u64, &small, struct {
        fn first(a: u64, b: u64) bool {
            return a > b;
        }
    }.first);
    for (small[0 .. small.len - 1], small[1..]) |a, b| {
        try std.testing.expect(a >= b);
    }

    // Beyond the insertion-sort threshold, on many equal keys.
    var large: [5000]u64 = undefined;
    for (&large, 0..) |*slot, index| {
        slot.* = @intCast((index * 31) % 97);
    }
    sortBy(u64, &large, struct {
        fn first(a: u64, b: u64) bool {
            return a > b;
        }
    }.first);
    for (large[0 .. large.len - 1], large[1..]) |a, b| {
        try std.testing.expect(a >= b);
    }
}

/// `writeHeadlessSummary` prints the human answer: the totals, the
/// folder's own children largest first, and the biggest files anywhere
/// under it.
fn writeHeadlessSummary(
    out: *std.Io.Writer,
    tree: *Tree,
    arena: std.mem.Allocator,
    root_path: []const u8,
    elapsed_ms: u64,
    workers: usize,
    cached: bool,
) !void {
    const root = tree.root.load(.acquire);

    var rows: std.ArrayList(HeadlessRow) = .empty;

    var iterator = root.children();

    while (iterator.next()) |child| {
        const kind = child.kind.load(.monotonic);

        try rows.append(arena, .{
            .name = if (kind == .small_files) "(small files)" else child.name(),
            .bytes = child.bytes.load(.monotonic),
            .files = child.files_count.load(.monotonic),
            .is_dir = kind == .directory,
        });
    }

    sortBy(HeadlessRow, rows.items, rowsByBytes);

    try out.print("{s}: ", .{root_path});
    try humanSize(out, root.bytes.load(.monotonic));
    try out.print(" in {d} files ({d} entries, {d} ms, {d} threads", .{
        root.files_count.load(.monotonic),
        tree.entries_scanned.load(.monotonic),
        elapsed_ms,
        workers,
    });

    if (cached) {
        try out.writeAll(", from the last scan's snapshot");
    }

    try out.writeAll(")\n\n");

    for (rows.items) |row| {
        const share: f64 = if (root.bytes.load(.monotonic) == 0)
            0
        else
            100.0 * @as(f64, @floatFromInt(row.bytes)) / @as(f64, @floatFromInt(root.bytes.load(.monotonic)));

        try out.print("  ", .{});
        try humanSize(out, row.bytes);
        try out.print("  {d:5.1}%  {s}{s}", .{
            share,
            row.name,
            if (row.is_dir) "/" else "",
        });

        if (row.files > 0) {
            try out.print("  ({d} files)", .{row.files});
        }

        try out.writeByte('\n');
    }

    try out.writeAll("\nLargest files:\n");

    var largest: std.ArrayList(HeadlessRow) = .empty;
    try collectLargest(arena, root, &largest, largest_files_count_max);
    sortBy(HeadlessRow, largest.items, rowsByBytes);

    for (largest.items) |row| {
        const path = try tree.nodePath(arena, row.node.?);

        try out.print("  ", .{});
        try humanSize(out, row.bytes);
        try out.print("  {s}\n", .{path});
    }
}

/// `collectLargest` gathers every file's node into `largest`, keeping only
/// the `keep` biggest it meets on the way, which keeps a whole-disk walk
/// from holding every file it saw.
fn collectLargest(
    arena: std.mem.Allocator,
    folder: *Node,
    largest: *std.ArrayList(HeadlessRow),
    keep: usize,
) !void {
    var iterator = folder.children();

    while (iterator.next()) |child| {
        const kind = child.kind.load(.monotonic);

        if (kind == .file) {
            const row = HeadlessRow{
                .name = "", // the printers name it through `nodePath`
                .bytes = child.bytes.load(.monotonic),
                .files = 1,
                .node = child,
            };

            try largest.append(arena, row);

            if (largest.items.len > keep * 4) {
                sortBy(HeadlessRow, largest.items, rowsByBytes);
                largest.shrinkRetainingCapacity(keep);
            }
        }

        if (kind == .directory) {
            try collectLargest(arena, child, largest, keep);
        }
    }
}

/// `writeHeadlessJson` prints the same scan as one JSON document, for
/// scripts.
fn writeHeadlessJson(
    out: *std.Io.Writer,
    tree: *Tree,
    arena: std.mem.Allocator,
    root_path: []const u8,
    elapsed_ms: u64,
    workers: usize,
    cached: bool,
) !void {
    const root = tree.root.load(.acquire);

    try out.print("{{\"root\":", .{});
    try writeJsonString(out, root_path);
    try out.print(",\"bytes\":{d},\"apparent\":{d},\"files\":{d},\"unreadable\":{d},\"cached\":{},\"entries\":{d},\"elapsed_ms\":{d},\"threads\":{d}", .{
        root.bytes.load(.monotonic),
        root.apparent.load(.monotonic),
        root.files_count.load(.monotonic),
        root.unreadable_count.load(.monotonic),
        cached,
        tree.entries_scanned.load(.monotonic),
        elapsed_ms,
        workers,
    });

    try out.writeAll(",\"children\":[");

    var rows: std.ArrayList(HeadlessRow) = .empty;

    var iterator = root.children();

    while (iterator.next()) |child| {
        const kind = child.kind.load(.monotonic);

        try rows.append(arena, .{
            .name = if (kind == .small_files) "(small files)" else child.name(),
            .bytes = child.bytes.load(.monotonic),
            .files = child.files_count.load(.monotonic),
            .node = child,
            .is_dir = kind == .directory,
        });
    }

    sortBy(HeadlessRow, rows.items, rowsByBytes);

    for (rows.items, 0..) |row, index| {
        if (index > 0) {
            try out.writeByte(',');
        }

        try out.writeAll("{\"name\":");
        try writeJsonString(out, row.name);
        try out.print(",\"bytes\":{d},\"apparent\":{d},\"files\":{d}}}", .{
            row.bytes,
            row.node.?.apparent.load(.monotonic),
            row.files,
        });
    }

    try out.writeAll("],");

    // The per-tag breakdown: every byte under its nearest tagged
    // ancestor, so code and the caches inside it report separately.
    classifyTree(tree);
    const totals = computeTagTotals(tree);
    try writeTagTotalsJson(out, &totals);

    try out.writeAll(",\"largest\":[");

    var largest: std.ArrayList(HeadlessRow) = .empty;
    try collectLargest(arena, root, &largest, largest_files_count_max);
    sortBy(HeadlessRow, largest.items, rowsByBytes);

    for (largest.items, 0..) |row, index| {
        if (index > 0) {
            try out.writeByte(',');
        }

        const path = try tree.nodePath(arena, row.node.?);

        try out.writeAll("{\"path\":");
        try writeJsonString(out, path);
        try out.print(",\"bytes\":{d}}}", .{row.bytes});
    }

    try out.writeAll("]}\n");
}

/// `humanSizeText` is `humanSizeInto` into a caller's buffer, for the
/// log lines that go through `printToStderr`.
fn humanSizeText(buffer: []u8, value: u64) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    humanSizeInto(&writer, value) catch {};
    return writer.buffered();
}

/// `plural` is the word for one, or with an s for more.
fn plural(count: usize, comptime word: []const u8) []const u8 {
    return if (count == 1) word else word ++ "s";
}

/// `humanSize` writes a size the way a person reads it: whole bytes below
/// a kilobyte, one decimal above.
fn humanSize(out: *std.Io.Writer, value: u64) !void {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };

    var size: f64 = @floatFromInt(value);
    var unit: usize = 0;

    while (size >= 1024 and unit < units.len - 1) {
        size /= 1024;
        unit += 1;
    }

    if (unit == 0) {
        try out.print("{d} B", .{value});
    } else {
        try out.print("{d:.1} {s}", .{ size, units[unit] });
    }
}

// ─── Listing Folders ──────────────────────────────────────────────────────
//
// A worker takes a folder, creates a node for each entry, and keeps the
// subfolders it found on its own stack, listing them depth first. When the
// shared queue runs low, it moves the oldest half of its stack there for
// the other workers. The scan is done when no folder is left to list.

/// A folder with this many entries in the last scan goes to the shared
/// queue as soon as it is found, so it starts early. Listing it takes its
/// worker tens of milliseconds or more, and the biggest, such as a Nix
/// store's 440,000-entry `.links`, most of a second; started last, it
/// would set when the scan ends.
const big_folder_entries_min = 16 * 1024;

/// `Scan` is one scan's shared state. Workers build every folder's path
/// from `start`, the folder the scan started from, and `start_path`; see
/// `Worker.folderPath`.
const Scan = struct {
    tree: *Tree,
    memory: *ScanMemory,
    start: *Node,
    start_path: [:0]const u8,
    queue: WorkQueue = .{},

    /// A full scan records the files with several hard links in
    /// `linked_files`; see `LinkedFiles`.
    is_full: bool,

    /// A widening scan grafts the tree it already has, rather than listing
    /// it again: this is the measured folder's path, the tree's own root.
    /// The scan of an ancestor reaches it exactly once, takes its totals
    /// and its children as they are, and spends its time on what the
    /// folder it just took in holds instead.
    graft_at: ?[:0]const u8 = null,

    linked_files: LinkedFiles = .{},

    /// `scratch` allocates what lives only as long as the scan: the queue,
    /// the linked files, and each worker's folders and predecessor index.
    /// These grow on the workers' threads and are freed when the scan ends.
    /// The page allocator returns their memory to the system then; the SMP
    /// allocator would keep it in the free lists of the threads that freed
    /// it, which the next scan's new threads rarely reuse, so every scan
    /// grew the process.
    const scratch = std.heap.page_allocator;

    fn deinit(scan: *Scan) void {
        scan.queue.items.deinit(scratch);
        scan.linked_files.deinit();
    }

    fn work(scan: *Scan, worker_index: usize) void {
        platform.initScanThread();
        defer platform.doneScanThread();

        var worker: Worker = .{ .scan = scan, .arena = &scan.memory.arenas[worker_index] };
        defer worker.deinit();

        while (exit_signal.load(.monotonic) == 0) {
            // Read before looking for work, so a folder pushed after the
            // look ends the wait at the bottom; see `Wakeup`.
            const seen = idle_wakeup.observe();

            if (worker.folders.pop() orelse
                scan.queue.pop()) |item|
            {
                const found_count = worker.listFolder(item);
                scan.queue.finishFolder(found_count);

                worker.share();

                continue;
            }

            // Nothing is queued, but a folder still being listed can add
            // more, until no folder is left.
            if (scan.queue.outstanding.load(.acquire) == 0) {
                return;
            }

            idle_wakeup.wait(seen, null);
        }
    }
};

/// A folder to list, with `predecessor`, the same folder in the tree the
/// scan replaces, if it was there.
const WorkItem = struct { folder: *Node, predecessor: ?*Node };

const Worker = struct {
    scan: *Scan,
    arena: *std.heap.ArenaAllocator,

    /// The folders this worker found and hasn't listed yet, the most recent
    /// last.
    folders: std.ArrayList(WorkItem) = .empty,

    /// The predecessor of the folder being listed, and for a big one, its
    /// children by name; see `indexPredecessorChildren`.
    predecessor: ?*Node = null,

    predecessor_children: std.StringHashMapUnmanaged(*Node) = .empty,

    // ── Buffers ──

    entries_buffer: [64 * 1024]u8 align(8) = undefined,
    path_buffer: [platform.path_max]u8 = undefined,

    /// Scratch for the skip-list check: the child path being matched
    /// against the globs, built per folder with no allocation.
    skip_path_buffer: [platform.path_max]u8 = undefined,

    fn deinit(worker: *Worker) void {
        worker.folders.deinit(Scan.scratch);
        worker.predecessor_children.deinit(Scan.scratch);
    }

    /// `listFolder` lists a folder and returns how many subfolders it put on
    /// the worker's own stack; see `WorkQueue.finishFolder`.
    fn listFolder(worker: *Worker, item: WorkItem) usize {
        const tree = worker.scan.tree;
        const folder = item.folder;

        // A folder whose path is too long to open is shown as unreadable.
        const path = worker.folderPath(folder) orelse {
            markUnreadable(folder);

            return 0;
        };

        // ── Incremental Reuse ──
        //
        // The same folder, by identity, with the same write time as the
        // tree the scan replaces: its listing can't have changed, so its
        // measured children are copied over and nothing is read. Only a
        // full scan reuses (a rescan was asked for on purpose), and only
        // a predecessor that was itself fully listed.
        if (scan_incremental and worker.scan.is_full) {
            if (item.predecessor) |earlier| {
                if (earlier.kind.load(.monotonic) == .directory and
                    folder.id_device != 0 and
                    folder.id_device == earlier.id_device and
                    folder.id_inode == earlier.id_inode and
                    folder.own_mtime == earlier.own_mtime and
                    // Write times have one-second resolution: a folder
                    // written in the second the snapshot was taken
                    // compares equal while holding different contents.
                    // Only a folder comfortably older than the snapshot
                    // is provably unchanged.
                    @as(i64, folder.own_mtime) + 2 <= worker.scan.tree.snapshot_taken)
                {
                    var iterator = earlier.children();

                    while (iterator.next()) |old_child| {
                        const copy = worker.copyInto(old_child, folder, old_child.name()) orelse {
                            _ = folder.unreadable_count.fetchAdd(1, .monotonic);
                            break;
                        };

                        folder.linkChild(copy);
                    }

                    const content = earlier.bytes.load(.monotonic) -| earlier.own_bytes;
                    addToTotals(folder, .{
                        .bytes = content,
                        .apparent = earlier.apparent.load(.monotonic) -| earlier.own_apparent,
                        .mtime = earlier.mtime.load(.monotonic),
                        .files_count = earlier.files_count.load(.monotonic),
                        .unreadable_count = earlier.unreadable_count.load(.monotonic),
                    });
                    folder.entries_count = earlier.entries_count;

                    return 0;
                }
            }
        }

        var listing = switch (platform.openFolder(path, &worker.entries_buffer, tree.mount)) {
            .listing => |listing| listing,

            // A folder that was removed or replaced since its parent was
            // listed stays an empty folder until the next scan.
            .vanished => return 0,

            .denied => {
                markUnreadable(folder);

                return 0;
            },

            .mount_point => {
                markMountPoint(folder);

                return 0;
            },
        };
        defer listing.close();

        worker.indexPredecessorChildren(item.predecessor);
        const found_start = worker.folders.items.len;

        var small_files: ?*Node = null;
        var pending: PendingTotals = .{};
        var entries_count: u64 = 0;

        // An exit discards the scan anyway, so the listing stops between
        // batches rather than holding up the exit to finish a folder of
        // hundreds of thousands of entries.
        while (exit_signal.load(.monotonic) == 0 and listing.readBatch()) {
            while (listing.next()) |entry| {
                entries_count += 1;
                pending.entries_count += 1;

                const name = entry.name;
                const status = entry.status orelse {
                    continue;
                };

                // A mount point is shown but counts nothing.
                if (!tree.isOnRootMount(status)) {
                    _ = worker.addChild(folder, name, .mount_point, 0, 0);

                    continue;
                }

                if (status.is_folder) {
                    // A folder on the skip list is shown and never read:
                    // one glob match per rule, and only when rules exist.
                    // `dir/**` matches `dir` itself, so skipping covers
                    // the named folder too. The child's path is built in
                    // a stack buffer — no allocation in the hot loop.
                    if (scan_skip_globs.len > 0 and path.len + 1 + name.len < platform.path_max) {
                        @memcpy(worker.skip_path_buffer[0..path.len], path[0..path.len]);
                        worker.skip_path_buffer[path.len] = '/';
                        @memcpy(worker.skip_path_buffer[path.len + 1 ..][0..name.len], name[0..name.len]);
                        const full = worker.skip_path_buffer[0 .. path.len + 1 + name.len];

                        var skipped = false;
                        for (scan_skip_globs) |glob| {
                            if (config.matchGlob(glob, full)) {
                                skipped = true;
                                break;
                            }
                        }

                        if (skipped) {
                            _ = worker.addChild(folder, name, .skipped, 0, 0);
                            continue;
                        }
                    }

                    // The folder the tree already measured lands here as a
                    // graft, with everything under it as it stood, and the
                    // scan spends no reads on it.
                    if (worker.scan.graft_at) |graft_at| {
                        if (graftsHere(worker, path, name, graft_at)) {
                            if (worker.graftSubtree(folder, name)) |grafted| {
                                pending.bytes += grafted.bytes;
                                pending.apparent += grafted.apparent;
                                pending.mtime = @max(pending.mtime, grafted.mtime);
                                pending.files_count += grafted.files_count;
                                pending.unreadable_count += grafted.unreadable_count;
                                pending.flush(tree, folder);
                            }

                            continue;
                        }
                    }

                    // Deeper than `[scan] max-depth` asks: shown, never
                    // read, like a skip-list folder.
                    if (scan_max_depth > 0 and folder.depth + 1 > scan_max_depth) {
                        _ = worker.addChild(folder, name, .skipped, 0, 0);
                        continue;
                    }

                    pending.bytes += worker.addSubfolder(folder, name, status);
                    pending.mtime = @max(pending.mtime, status.mtime);
                } else {
                    // Every name of a file counts as a file.
                    const name_bytes = worker.nameBytes(status, path, name);
                    const bytes = name_bytes.share + name_bytes.hidden_shares;
                    const apparent = name_bytes.apparent_share;

                    var node: ?*Node = null;

                    if (name_bytes.share >= file_node_bytes_min) {
                        if (worker.addChild(folder, name, .file, bytes, 1)) |child| {
                            node = child.node;
                        }
                    } else {
                        // The folder's smaller files share one node, created
                        // with the first of them.
                        if (small_files == null) {
                            if (worker.addChild(folder, "", .small_files, 0, 0)) |child| {
                                small_files = child.node;
                            }
                        }

                        if (small_files) |small_files_node| {
                            _ = small_files_node.bytes.fetchAdd(bytes, .monotonic);
                            _ = small_files_node.apparent.fetchAdd(apparent, .monotonic);
                            fetchMaxU32(&small_files_node.mtime, status.mtime);

                            addSaturating(&small_files_node.files_count, 1);
                        }

                        node = small_files;
                    }

                    if (node != small_files) {
                        if (node) |file_node| {
                            _ = file_node.apparent.fetchAdd(apparent, .monotonic);
                            fetchMaxU32(&file_node.mtime, status.mtime);
                        }
                    }

                    pending.bytes += bytes;
                    pending.apparent += apparent;
                    pending.mtime = @max(pending.mtime, status.mtime);
                    pending.files_count += 1;

                    if (worker.scan.is_full and status.links_count > 1) {
                        if (node) |counted_by| {
                            worker.scan.linked_files.record(
                                status,
                                nameKey(path, name),
                                counted_by,
                            );
                        }
                    }
                }

                if (pending.entries_count >= PendingTotals.flush_entries_count) {
                    pending.flush(tree, folder);
                }
            }
        }

        pending.flush(tree, folder);
        folder.entries_count = std.math.lossyCast(u32, entries_count);

        return worker.folders.items.len - found_start;
    }

    /// `folderPath` writes a folder's path into the path buffer: the scan's
    /// start path, then "/" and each name below the start. It returns null
    /// when the path is too long to open.
    fn folderPath(worker: *Worker, folder: *Node) ?[:0]const u8 {
        const scan = worker.scan;
        if (folder == scan.start) {
            return scan.start_path;
        }

        // Below "/", the first name's "/" is the root's own.
        const prefix = if (std.mem.eql(u8, scan.start_path, "/")) "" else scan.start_path;

        var size = prefix.len;
        var node = folder;

        while (node != scan.start) : (node = node.parent orelse {
            unreachable;
        }) {
            size += 1 + node.name_size;
        }

        if (size >= worker.path_buffer.len) {
            return null;
        }

        const buffer = &worker.path_buffer;
        buffer[size] = 0;

        var end = size;

        node = folder;

        while (node != scan.start) : (node = node.parent orelse {
            unreachable;
        }) {
            const name = node.name();
            end -= name.len;
            @memcpy(buffer[end..][0..name.len], name);
            end -= 1;
            buffer[end] = '/';
        }

        @memcpy(buffer[0..prefix.len], prefix);

        return buffer[0..size :0];
    }

    /// `NameBytes` is what one name of a file counts: its even share, and
    /// for the name chosen to stand for names no scan can see, their shares.
    /// The even share alone picks the node that counts the name, as in the
    /// full scan, which adds the hidden shares only once it has listed
    /// everything.
    const NameBytes = struct {
        share: u64,
        apparent_share: u64,
        hidden_shares: u64 = 0,
    };

    /// `nameBytes` is what one name of a file counts. A file with several
    /// hard links takes its space once, however many folders name it, so
    /// each name counts an equal share, and the folders holding all its
    /// names add up to its size, short of the division's remainder. `du`
    /// counts the whole file at whichever name it meets first, which for
    /// parallel workers changes from scan to scan, so a folder would seem to
    /// grow or shrink by files nobody touched.
    ///
    /// A full scan adds the shares of names it can't see to a name it chose
    /// once it has listed everything; see `LinkedFiles`. A rescan gives the
    /// same name the same extra, from `Tree.partly_hidden`, as
    /// `hidden_shares`, which also takes the division's remainder.
    fn nameBytes(
        worker: *Worker,
        status: platform.Status,
        folder_path: []const u8,
        name: []const u8,
    ) NameBytes {
        const bytes = status.bytes;
        const apparent = status.size;

        if (status.links_count <= 1) {
            return .{ .share = bytes, .apparent_share = apparent };
        }

        const even_share = bytes / status.links_count;
        const even_apparent = apparent / status.links_count;

        if (worker.scan.is_full) {
            return .{ .share = even_share, .apparent_share = even_apparent };
        }

        const file = worker.scan.tree.partly_hidden.get(.of(status)) orelse {
            return .{ .share = even_share, .apparent_share = even_apparent };
        };

        if (nameKey(folder_path, name) != file.chosen_key) {
            return .{ .share = even_share, .apparent_share = even_apparent };
        }

        const visible_count = status.links_count -| file.hidden_count;

        return .{
            .share = even_share,
            .apparent_share = even_apparent,
            .hidden_shares = bytes -| even_share * visible_count,
        };
    }

    /// `graftsHere` tells whether the entry named `name` in the folder at
    /// `folder_path` is the measured folder a widening scan grafts. The
    /// lengths decide for almost every folder, which is the whole cost.
    fn graftsHere(
        worker: *Worker,
        folder_path: []const u8,
        name: []const u8,
        graft_at: []const u8,
    ) bool {
        _ = worker;

        if (graft_at.len != folder_path.len + 1 + name.len) {
            return false;
        }

        if (!std.mem.eql(u8, folder_path, graft_at[0..folder_path.len])) {
            return false;
        }

        if (graft_at[folder_path.len] != '/') {
            return false;
        }

        return std.mem.eql(u8, name, graft_at[folder_path.len + 1 ..]);
    }

    /// What one graft adds to the folder and folders above it.
    const Graft = struct {
        bytes: u64,
        apparent: u64,
        mtime: u32,
        files_count: u64,
        unreadable_count: u64,
    };

    /// `graftSubtree` copies the tree's measured subtree under `parent`,
    /// named `name`, with its totals as they stand. The old tree outlives
    /// the copy: it is retired only when the whole replacement is
    /// published, and scans run one at a time. Without memory for the
    /// copy, the folder is listed the ordinary way instead.
    fn graftSubtree(worker: *Worker, parent: *Node, name: []const u8) ?Graft {
        const scan = worker.scan;
        const old = scan.tree.root.load(.acquire);

        const node = worker.copyInto(old, parent, name) orelse {
            return null;
        };

        // The copy stands in the folder's list of children like a listed
        // folder would; its totals go to the folders above with the flush
        // that follows.
        parent.linkChild(node);

        return .{
            .bytes = node.bytes.load(.monotonic),
            .apparent = node.apparent.load(.monotonic),
            .mtime = node.mtime.load(.monotonic),
            .files_count = node.files_count.load(.monotonic),
            .unreadable_count = node.unreadable_count.load(.monotonic),
        };
    }

    /// `copyInto` makes a deep copy of `old` as a child of `parent`, named
    /// `name`. The totals ride across whole; children land with the same
    /// names, so the page can't tell a graft from a listing.
    fn copyInto(worker: *Worker, old: *Node, parent: *Node, name: []const u8) ?*Node {
        const node = Node.create(worker.arena, .{
            .parent = parent,
            .bytes = .init(old.bytes.load(.monotonic)),
            .apparent = .init(old.apparent.load(.monotonic)),
            .mtime = .init(old.mtime.load(.monotonic)),
            .files_count = .init(old.files_count.load(.monotonic)),
            .unreadable_count = .init(old.unreadable_count.load(.monotonic)),
            .snapshot_bytes = old.snapshot_bytes,
            .entries_count = old.entries_count,
            .kind = .init(old.kind.load(.monotonic)),
            .id_device = old.id_device,
            .id_inode = old.id_inode,
            .own_mtime = old.own_mtime,
            .own_bytes = old.own_bytes,
            .own_apparent = old.own_apparent,
            .depth = old.depth,
        }, name) catch {
            return null;
        };

        var iterator = old.children();

        while (iterator.next()) |child| {
            const copy = worker.copyInto(child, node, child.name()) orelse {
                // A child lost to memory leaves a hole; the folder keeps
                // saying what it measured, which the page marks.
                _ = node.unreadable_count.fetchAdd(1, .monotonic);
                break;
            };

            node.linkChild(copy);
        }

        return node;
    }

    /// `addSubfolder` adds a folder found in `parent` for listing. It
    /// returns the bytes of the folder's own inode, which count toward the
    /// folder and the folders above it; the folder's apparent size rides
    /// the same way.
    fn addSubfolder(worker: *Worker, parent: *Node, name: []const u8, status: platform.Status) u64 {
        const scan = worker.scan;
        const bytes = status.bytes;
        const apparent = status.size;

        const child = worker.addChild(parent, name, .directory, bytes, 0) orelse {
            return 0;
        };

        _ = child.node.apparent.fetchAdd(apparent, .monotonic);

        // Identity for an incremental rescan; see `Node`.
        child.node.id_device = @truncate(status.device);
        child.node.id_inode = @truncate(status.inode);
        child.node.own_mtime = status.mtime;
        child.node.own_bytes = bytes;
        child.node.own_apparent = apparent;
        child.node.depth = parent.depth + 1;

        const item: WorkItem = .{ .folder = child.node, .predecessor = child.predecessor };

        // A folder that was big in the last scan starts as soon as another
        // worker is free; see `big_folder_entries_min`.
        if (child.predecessor) |earlier| {
            if (earlier.entries_count >= big_folder_entries_min) {
                // It counts as work left before another worker can take it;
                // without memory to share it, it stays with this worker.
                _ = scan.queue.outstanding.fetchAdd(1, .monotonic);

                if (scan.queue.push(&.{item})) {
                    idle_wakeup.signal();

                    return bytes;
                } else |_| {
                    _ = scan.queue.outstanding.fetchSub(1, .monotonic);
                }
            }
        }

        worker.folders.append(Scan.scratch, item) catch {};

        return bytes;
    }

    const NewChild = struct { node: *Node, predecessor: ?*Node };

    /// `addChild` creates and links a child of `parent`. It returns the
    /// child with its predecessor, the same path in the tree the scan
    /// replaces, whose snapshot size the child takes over.
    fn addChild(
        worker: *Worker,
        parent: *Node,
        name: []const u8,
        kind: Kind,
        bytes: u64,
        files_count: u32,
    ) ?NewChild {
        const predecessor = worker.findPredecessorChild(name);
        const node = Node.create(worker.arena, .{
            .parent = parent,
            .bytes = .init(bytes),
            .files_count = .init(files_count),
            .snapshot_bytes = if (predecessor) |earlier|
                earlier.snapshot_bytes
            else
                0,
            .kind = .init(kind),
        }, name) catch {
            return null;
        };

        parent.linkChild(node);

        return .{ .node = node, .predecessor = predecessor };
    }

    /// `indexPredecessorChildren` takes the predecessor of the folder to
    /// list, and for a big one, indexes its children by name for
    /// `findPredecessorChild`. Searching a small folder's few children
    /// directly costs less than indexing them.
    fn indexPredecessorChildren(worker: *Worker, predecessor: ?*Node) void {
        worker.predecessor = predecessor;

        // Clearing a map clears its whole capacity, so an empty map is left
        // alone, and a big one is freed rather than cleared for every later
        // folder.
        const index = &worker.predecessor_children;

        if (index.count() > 0) {
            if (index.capacity() > 1024) {
                index.clearAndFree(Scan.scratch);
            } else {
                index.clearRetainingCapacity();
            }
        }

        const folder = predecessor orelse {
            return;
        };

        if (folder.countChildren() <= 16) {
            return;
        }

        // Reserving room for every child at once spares the index growing
        // and rehashing step by step. Without the memory, the direct search
        // finds every child.
        index.ensureTotalCapacity(Scan.scratch, folder.countChildren()) catch {
            return;
        };

        var iterator = folder.children();

        while (iterator.next()) |child| {
            index.putAssumeCapacity(child.name(), child);
        }
    }

    /// `findPredecessorChild` finds the child named `name` of the folder's
    /// predecessor. The small-files node's empty name finds the
    /// predecessor's small-files node, as no entry has an empty name.
    fn findPredecessorChild(worker: *Worker, name: []const u8) ?*Node {
        const predecessor = worker.predecessor orelse {
            return null;
        };

        if (worker.predecessor_children.count() > 0) {
            return worker.predecessor_children.get(name);
        }

        return predecessor.findChild(name);
    }

    /// `share` moves the oldest half of this worker's folders to the shared
    /// queue when the queue has fewer folders than there are workers. The
    /// oldest folders are the shallowest, with the most work below them.
    fn share(worker: *Worker) void {
        const queue = &worker.scan.queue;
        if (queue.items_count.load(.monotonic) >= worker.scan.tree.workers_count) {
            return;
        }

        const folders = worker.folders.items;
        if (folders.len < 2) {
            return;
        }

        const shared_count = folders.len / 2;
        queue.push(folders[0..shared_count]) catch {
            return;
        };
        worker.folders.replaceRangeAssumeCapacity(0, shared_count, &.{});

        idle_wakeup.signal();
    }
};

/// `nameKey` identifies a file's name by a hash of its path. The key of a
/// name stays the same from scan to scan, as its path does.
fn nameKey(folder_path: []const u8, name: []const u8) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(folder_path);
    hasher.update("/");
    hasher.update(name);

    return hasher.final();
}

/// `PendingTotals` holds what a listing found since it last added to the
/// shared counters. Adding in batches lets the page see progress inside big
/// folders without atomic adds per entry on every folder above.
const PendingTotals = struct {
    entries_count: u64 = 0,
    bytes: u64 = 0,
    apparent: u64 = 0,
    mtime: u32 = 0,
    files_count: u64 = 0,
    unreadable_count: u64 = 0,

    const flush_entries_count = 1024;

    fn flush(pending: *PendingTotals, tree: *Tree, folder: *Node) void {
        _ = tree.entries_scanned.fetchAdd(pending.entries_count, .monotonic);

        if (pending.bytes != 0 or pending.apparent != 0 or pending.mtime != 0 or
            pending.files_count != 0 or pending.unreadable_count != 0)
        {
            addToTotals(folder, .{
                .bytes = pending.bytes,
                .apparent = pending.apparent,
                .mtime = pending.mtime,
                .files_count = @intCast(pending.files_count),
                .unreadable_count = @intCast(pending.unreadable_count),
            });
        }

        pending.* = .{};
    }
};

/// `markUnreadable` marks a folder the scan can't list, and counts it in its
/// own and every folder above's `unreadable_count`.
fn markUnreadable(folder: *Node) void {
    folder.kind.store(.unreadable, .monotonic);
    addToTotals(folder, .{ .unreadable_count = 1 });
}

/// `markMountPoint` marks a folder that opened into another mount, which
/// only some platforms find this late; see `OpenedFolder` in platform/. It
/// keeps the bytes its parent's listing gave it: those of the folder under
/// the mount, which is on the scanned filesystem.
fn markMountPoint(folder: *Node) void {
    folder.kind.store(.mount_point, .monotonic);
}

/// `WorkQueue` holds the folders the workers share. `outstanding` counts
/// the folders found and not yet listed, whether they are in this queue or
/// on a worker's own stack; it reaches 0 only when the whole scan is done.
const WorkQueue = struct {
    lock: SpinLock = .{},
    items: std.ArrayList(WorkItem) = .empty,
    outstanding: Atomic(usize) = .init(0),

    /// `items.len`, for a check without the lock.
    items_count: Atomic(usize) = .init(0),

    fn push(queue: *WorkQueue, batch: []const WorkItem) !void {
        queue.lock.lock();
        defer queue.lock.unlock();

        try queue.items.appendSlice(Scan.scratch, batch);
        queue.items_count.store(queue.items.items.len, .monotonic);
    }

    /// `finishFolder` counts a listed folder done and the `found_count`
    /// subfolders it put on its worker's stack as work left, in one update,
    /// so the count can't reach 0 while any are left. The update that takes
    /// it to 0 ends the scan and wakes the workers waiting for more.
    fn finishFolder(queue: *WorkQueue, found_count: usize) void {
        if (found_count > 1) {
            _ = queue.outstanding.fetchAdd(found_count - 1, .acq_rel);
        } else if (found_count == 0 and queue.outstanding.fetchSub(1, .acq_rel) == 1) {
            idle_wakeup.signal();
        }
    }

    fn pop(queue: *WorkQueue) ?WorkItem {
        if (queue.items_count.load(.monotonic) == 0) {
            return null;
        }

        queue.lock.lock();
        defer queue.lock.unlock();

        const item = queue.items.pop();
        queue.items_count.store(queue.items.items.len, .monotonic);

        return item;
    }
};

const SpinLock = struct {
    is_locked: Atomic(bool) = .init(false),

    fn lock(spin_lock: *SpinLock) void {
        while (spin_lock.is_locked.swap(true, .acquire)) {
            while (spin_lock.is_locked.load(.monotonic)) {
                std.atomic.spinLoopHint();
            }
        }
    }

    fn unlock(spin_lock: *SpinLock) void {
        spin_lock.is_locked.store(false, .release);
    }
};

/// `LinkedFiles` is what a full scan learns about the files with several
/// hard links: how many names each has, and how many of them the scan saw.
/// A name the scan didn't see is in a folder it can't read, such as where
/// snapd keeps a second name of every snap for root alone, or for a root
/// that isn't `/`, outside the root. `du -x` counts such a file whole at the
/// first name it sees; diskview gives the unseen names' shares to the name
/// with the smallest key among those seen (see `nameKey`), which every scan
/// chooses alike.
///
/// The set is sharded so the workers rarely wait on each other, and lives
/// in `Scan.scratch` until the scan ends.
const LinkedFiles = struct {
    const shards_count = 64;

    const Sighting = struct {
        names_count: u32,
        seen_count: u32,
        bytes: u64,
        chosen_key: u64,

        /// The node that counted the chosen name: its file's own node, or
        /// its folder's small-files node.
        chosen: *Node,
    };

    /// Each shard has a cache line of its own, so workers taking locks of
    /// neighbouring shards don't slow each other down.
    shards: [shards_count]struct {
        lock: SpinLock align(std.atomic.cache_line) = .{},
        files: std.AutoHashMapUnmanaged(Inode, Sighting) = .empty,
    } = @splat(.{}),

    /// `record` notes one name of a file. Without memory to note it, the
    /// file's names keep their shares.
    fn record(linked_files: *LinkedFiles, status: platform.Status, key: u64, counted_by: *Node) void {
        const inode: Inode = .of(status);
        const shard_index: usize = @truncate(inode.number *% 0x9E3779B97F4A7C15 >> 58);
        const shard = &linked_files.shards[shard_index];

        shard.lock.lock();
        defer shard.lock.unlock();

        const entry = shard.files.getOrPut(Scan.scratch, inode) catch {
            return;
        };

        if (!entry.found_existing) {
            entry.value_ptr.* = .{
                .names_count = status.links_count,
                .seen_count = 1,
                .bytes = status.bytes,
                .chosen_key = key,
                .chosen = counted_by,
            };

            return;
        }

        const sighting = entry.value_ptr;
        sighting.seen_count += 1;

        if (key < sighting.chosen_key) {
            sighting.chosen_key = key;
            sighting.chosen = counted_by;
        }
    }

    /// `creditHiddenNames` adds, for every file the scan saw under fewer
    /// names than it has, the unseen names' shares to its chosen name and
    /// the folders above, and returns those files for the rescans after
    /// this scan. The coordinator calls it once the workers are done.
    fn creditHiddenNames(
        linked_files: *LinkedFiles,
        gpa: std.mem.Allocator,
    ) std.AutoHashMapUnmanaged(Inode, PartlyHiddenFile) {
        var partly_hidden: std.AutoHashMapUnmanaged(Inode, PartlyHiddenFile) = .empty;

        for (&linked_files.shards) |*shard| {
            var entries = shard.files.iterator();

            while (entries.next()) |entry| {
                const sighting = entry.value_ptr;
                if (sighting.seen_count >= sighting.names_count) {
                    continue;
                }

                const even_share = sighting.bytes / sighting.names_count;
                addToTotals(sighting.chosen, .{
                    .bytes = sighting.bytes - even_share * sighting.seen_count,
                });

                partly_hidden.put(gpa, entry.key_ptr.*, .{
                    .hidden_count = sighting.names_count - sighting.seen_count,
                    .chosen_key = sighting.chosen_key,
                }) catch {};
            }
        }

        return partly_hidden;
    }

    fn deinit(linked_files: *LinkedFiles) void {
        for (&linked_files.shards) |*shard| {
            shard.files.deinit(Scan.scratch);
        }
    }
};

// ─── Snapshot ─────────────────────────────────────────────────────────────
//
// A snapshot is the tree in preorder. Each node's children count tells the
// loader where its children end:
//
//     header   "diskview snapshot 5\n", i64 taken (Unix seconds)
//     node     u8 kind, u64 bytes, u64 files, u32 entries, u32 children
//              count, u32 name size, name bytes; then its children
//
// Integers are little-endian, and small-files nodes have no name. Each root
// has its own snapshot under ~/.cache/diskview, named by a hash of the
// root's path.

// Snapshot format 8: adds each folder's identity and own write time,
// for incremental rescans.
const snapshot_magic = "diskview snapshot 8\n";

// ─── rm ───────────────────────────────────────────────────────────────────

fn cmdRm(arena: std.mem.Allocator, init: std.process.Init.Minimal, args: []const [:0]const u8) !void {
    var yes = false;
    var permanent = false;
    var paths_list: std.ArrayList([]const u8) = .empty;

    var index: usize = 0;

    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (std.mem.eql(u8, arg, "--yes") or std.mem.eql(u8, arg, "-y")) {
            yes = true;
        } else if (std.mem.eql(u8, arg, "--permanent")) {
            permanent = true;
        } else if (std.mem.eql(u8, arg, "--trash")) {
            permanent = false;
        } else if (std.mem.eql(u8, arg, "--read-only")) {
            exitWithError("rm: --read-only disables removal; run rm without it", .{});
        } else if (std.mem.startsWith(u8, arg, "-")) {
            exitWithError("unknown rm flag '{s}'", .{arg});
        } else {
            try paths_list.append(arena, arg);
        }
    }

    if (paths_list.items.len == 0) {
        exitWithError("usage: diskview rm [--yes] [--permanent] PATH...", .{});
    }

    const paths = try pathSetFor(arena, init);
    const settings = config.Settings.load(arena, try paths.settings_file(arena)) catch config.Settings{};
    applyClassifyNames(arena, &settings);
    const mode: config.CleanMode = if (permanent) .permanent else settings.clean_mode;

    // The deny half of the policy applies to `rm` too: a path the policy
    // blacklists never goes, whatever the command line says — and the
    // admin floor's denies ride on top, since they cannot be talked
    // out of by any user rule.
    const rm_effective = try effectivePolicy(arena, paths, null, &settings, "rm");
    const policy: ?config.Policy = rm_effective.policy;

    // One guard for the whole batch: root "/" makes Guard.check's
    // under-root rule pass-through (checkAnywhere did the real
    // refusals), while its trash-dir resolution and mount stay honest.
    const mount_status = platform.statPath("/") orelse {
        exitWithError("can't stat the filesystem root", .{});
    };
    const guard = try arena.create(removal.Guard);
    guard.* = .{
        .root_path = "/",
        .home_path = homeDirectory(init),
        .mount = platform.Mount.of(mount_status),
    };

    // ── Check everything before touching anything ──

    const Candidate = struct {
        original: []const u8,
        resolved: [:0]const u8,
        is_dir: bool,
        size: u64,
        refusal: ?removal.Refusal,
        blacklisted: bool,
    };

    var candidates: std.ArrayList(Candidate) = .empty;

    for (paths_list.items) |raw| {
        var candidate: Candidate = .{
            .original = raw,
            .resolved = "",
            .is_dir = false,
            .size = 0,
            .refusal = null,
            .blacklisted = false,
        };

        const resolved = platform.realPath(arena, raw) catch |err| switch (err) {
            error.FileNotFound => {
                candidate.refusal = .gone_from_disk;
                try candidates.append(arena, candidate);
                continue;
            },
            else => {
                exitWithError("can't resolve {s}: {t}", .{ raw, err });
            },
        };
        candidate.resolved = resolved;

        const status = platform.statPath(resolved) orelse {
            candidate.refusal = .gone_from_disk;
            try candidates.append(arena, candidate);
            continue;
        };
        candidate.is_dir = status.is_folder;
        candidate.size = status.size;

        if (guard.checkAnywhere(resolved, status.is_folder, false)) |refusal| {
            candidate.refusal = refusal;
        }

        if (classify.neverTouch(resolved)) {
            candidate.refusal = .system_tree; // reported as a protected store
        }

        if (policy) |p| {
            // For rm, only the deny half of the policy matters: the
            // command is its own allow.
            if (p.denies(resolved, "")) {
                candidate.blacklisted = true;
                candidate.refusal = .system_tree;
            }
        }

        try candidates.append(arena, candidate);
    }

    var refused: usize = 0;
    var total: u64 = 0;

    for (candidates.items) |candidate| {
        if (candidate.refusal != null or candidate.blacklisted) {
            refused += 1;
            const reason = if (candidate.blacklisted)
                "blacklisted by policy"
            else
                (candidate.refusal.?).text();
            printToStderr("diskview: refusing {s}: {s}\n", .{ candidate.original, reason });
        } else if (!candidate.is_dir) {
            // A folder's own size is its directory entry, a few KiB, so
            // only files are sized: rm doesn't scan what a folder holds.
            total += candidate.size;
        }
    }

    if (refused == candidates.items.len) {
        printToStderr("diskview: nothing to delete\n", .{});
        std.process.exit(1);
    }

    // ── Confirm ──

    var body: std.Io.Writer.Allocating = .init(arena);
    const out = &body.writer;

    try out.print("{d} {s}", .{ candidates.items.len - refused, plural(candidates.items.len - refused, "path") });
    if (total > 0) {
        try out.writeAll(", ");
        try humanSizeInto(out, total);
    }
    try out.writeAll(":\n");

    for (candidates.items) |candidate| {
        if (candidate.refusal != null or candidate.blacklisted) {
            continue;
        }
        try out.writeAll("  ");
        try out.writeAll(candidate.original);
        try out.writeAll("  (");
        if (candidate.is_dir) {
            try out.writeAll("folder");
        } else {
            try humanSizeInto(out, candidate.size);
        }
        try out.writeAll(")\n");
    }

    try out.print("  mode: {s}\n", .{@tagName(mode)});
    try writeAll(1, body.written());

    if (!yes) {
        if (!platform.stdinIsTty()) {
            printToStderr("diskview: refusing to delete without --yes when standard input is not a terminal\n", .{});
            std.process.exit(2);
        }

        try writeAll(1, "Proceed? [y/N] ");
        var answer_buf: [64]u8 = undefined;
        const answer = platform.readStdinLine(&answer_buf) orelse "";
        const confirmed = std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");

        if (!confirmed) {
            printToStderr("diskview: aborted\n", .{});
            std.process.exit(1);
        }
    }

    // ── Execute ──

    var ok_count: u64 = 0;
    var freed: u64 = 0;
    var failures: usize = 0;
    const verb: []const u8 = if (mode == .permanent) "deleted" else "trashed";

    for (candidates.items) |candidate| {
        if (candidate.refusal != null or candidate.blacklisted) {
            continue;
        }

        var refusal: ?removal.Refusal = null;

        if (mode == .permanent) {
            removal.deletePermanently(arena, guard, candidate.resolved, &refusal) catch {};
        } else {
            _ = removal.moveToTrash(arena, guard, candidate.resolved, &refusal) catch {};
        }

        const outcome_ok = refusal == null;

        if (outcome_ok) {
            ok_count += 1;
            freed += candidate.size;
            printToStderr("diskview: {s} {s}\n", .{ candidate.original, verb });
        } else {
            failures += 1;
            const reason = refusal.?.text();
            printToStderr("diskview: FAILED {s}: {s}\n", .{ candidate.original, reason });
        }
    }

    if (ok_count > 0) {
        var host_buf: [256]u8 = undefined;
        const host = platform.nodeName(&host_buf) orelse "";
        const state_file = try paths.history_file(arena);

        history_mod.appendEvent(
            state_file,
            settings.history_rotation_bytes,
            .{
                .ts = unixSeconds(),
                .host = host,
                .event = "rm",
                .root = paths_list.items[0],
                .mode = @tagName(mode),
                .count = ok_count,
                .bytes_freed = freed,
            },
        ) catch {};

        var size_buffer: [32]u8 = undefined;
        printToStderr("diskview: {s} {d} {s}, {s} freed\n", .{ verb, ok_count, plural(ok_count, "path"), humanSizeText(&size_buffer, freed) });
    }

    if (failures > 0 or refused > 0) {
        std.process.exit(1);
    }
}

// ─── Subcommands ──────────────────────────────────────────────────────────
//
// `diskview history`, `diskview config`, `diskview policy validate` —
// read-only commands over the files diskview already keeps, plus the
// dispatch stubs for `clean` and `rm`, which land with the policy
// engine. Everything here never deletes anything.

fn cmdNotYet(name: []const u8) noreturn {
    exitWithError("'{s}' lands with the cleanup milestone; it is not in this build yet", .{name});
}

/// `pathSetFor` resolves where this machine keeps diskview's files:
/// XDG bases on Linux and macOS (with home fallbacks), %LOCALAPPDATA% /
/// %APPDATA% on Windows.
fn pathSetFor(arena: std.mem.Allocator, init: std.process.Init.Minimal) !config.PathSet {
    const home = homeDirectory(init) orelse "/tmp";

    if (builtin.os.tag == .windows) {
        const local = platform.variable("LOCALAPPDATA") orelse
            (try std.fmt.allocPrintSentinel(arena, "{s}\\AppData\\Local", .{home}, 0));
        const roaming = platform.variable("APPDATA") orelse
            (try std.fmt.allocPrintSentinel(arena, "{s}\\AppData\\Roaming", .{home}, 0));

        return config.PathSet.resolve(arena, home, local, roaming, local);
    }

    const xdg_cache = envPosix(init, "XDG_CACHE_HOME") orelse
        (try std.fmt.allocPrintSentinel(arena, "{s}/.cache", .{home}, 0));
    const xdg_config = envPosix(init, "XDG_CONFIG_HOME") orelse
        (try std.fmt.allocPrintSentinel(arena, "{s}/.config", .{home}, 0));
    const xdg_state = envPosix(init, "XDG_STATE_HOME") orelse
        (try std.fmt.allocPrintSentinel(arena, "{s}/.local/state", .{home}, 0));

    return config.PathSet.resolve(arena, home, xdg_cache, xdg_config, xdg_state);
}

fn envPosix(init: std.process.Init.Minimal, name: []const u8) ?[:0]const u8 {
    if (builtin.os.tag == .windows) {
        return null;
    }

    const value = init.environ.getPosix(name) orelse {
        return null;
    };

    // An XDG variable must be absolute to count; a relative one is
    // treated as unset, per the spec.
    if (value.len == 0 or value[0] != '/') {
        return null;
    }

    return value;
}

/// `floorPath` names the admin-owned policy floor: `/etc` on the POSIX
/// systems, ProgramData on Windows — the one place a user's rules can
/// never overrule. Null when the platform has no base to put it in.
fn floorPath(arena: std.mem.Allocator) ?[:0]const u8 {
    if (builtin.os.tag == .windows) {
        const program_data = platform.variable("PROGRAMDATA") orelse return null;
        return std.fmt.allocPrintSentinel(arena, "{s}\\diskview\\policy.deny", .{program_data}, 0) catch null;
    }

    return "/etc/diskview/policy.deny";
}

const EffectivePolicy = struct {
    policy: config.Policy,
    path: [:0]const u8,
    floor_applied: bool,
};

/// `effectivePolicy` loads the user's policy — file, or the narrow
/// built-in default — and layers the admin floor's denies underneath
/// it. Deny wins within one file; the floor makes deny win across
/// files. A floor that tries to grant anything refuses the run.
fn effectivePolicy(
    arena: std.mem.Allocator,
    paths: config.PathSet,
    policy_arg: ?[]const u8,
    settings: *const config.Settings,
    comptime verb: []const u8,
) !EffectivePolicy {
    const policy_path = if (policy_arg) |pa| try arena.dupeZ(u8, pa) else try paths.policy_file(arena);
    var had_file = true;
    const user = config.Policy.load(arena, policy_path, paths.home) catch |err| switch (err) {
        error.OpenFailed => blk: {
            had_file = false;
            break :blk config.Policy{ .allow_tags = &.{ "cache", "build" } };
        },
        error.BadConfig => {
            printToStderr("diskview: policy {s} is invalid; " ++ verb ++ " refuses to run\n", .{policy_path});
            std.process.exit(1);
        },
        else => return err,
    };

    // A policy anyone else on the machine can edit isn't this user's
    // policy: group- or world-writable warns by default, and refuses
    // when [security] require-safe-policy-perms is on.
    if (had_file) {
        if (platform.fileIsShared(policy_path) orelse false) {
            if (settings.security_safe_perms) {
                printToStderr("diskview: policy {s} is writable by group or others; " ++ verb ++ " refuses to run (chmod it, or turn off [security] require-safe-policy-perms)\n", .{policy_path});
                std.process.exit(1);
            }
            printToStderr("diskview: warning: policy {s} is writable by group or others — anyone on this machine can change what it allows\n", .{policy_path});
        }
    }

    if (floorPath(arena)) |floor| {
        const floor_policy = config.Policy.loadFloor(arena, floor, paths.home) catch |err| switch (err) {
            error.OpenFailed => null,
            error.BadConfig => {
                printToStderr("diskview: the policy floor {s} is invalid; refusing to run\n", .{floor});
                std.process.exit(1);
            },
            else => return err,
        };

        if (floor_policy) |f| {
            // The floor is only as good as its permissions: one that
            // others can edit is a deny list anyone can empty.
            if (platform.fileIsShared(floor) orelse false) {
                if (settings.security_safe_perms) {
                    printToStderr("diskview: the policy floor {s} is writable by group or others; " ++ verb ++ " refuses to run\n", .{floor});
                    std.process.exit(1);
                }
                printToStderr("diskview: warning: the policy floor {s} is writable by group or others — anyone on this machine can edit it\n", .{floor});
            }

            return .{
                .policy = try config.mergeFloors(arena, user, f),
                .path = policy_path,
                .floor_applied = true,
            };
        }
    }

    return .{ .policy = user, .path = policy_path, .floor_applied = false };
}

/// `writeHistoryResponse` is `/api/history`: the scans of one root,
/// the newest `limit` of them, and the clean events under it.
fn writeHistoryResponse(arena: std.mem.Allocator, out: *std.Io.Writer, root_path: []const u8, limit: usize) !void {
    const empty = "{\"scans\":[],\"events\":[]}";

    const paths = app_paths orelse {
        try out.writeAll(empty);
        return;
    };

    const file = try paths.history_file(arena);
    const records = history_mod.loadAll(arena, file) catch {
        try out.writeAll(empty);
        return;
    };

    var scans: std.ArrayList(history_mod.ScanRecord) = .empty;
    var events: std.ArrayList(history_mod.EventRecord) = .empty;

    for (records) |record| {
        switch (record) {
            .scan => |scan| {
                if (std.mem.eql(u8, scan.root, root_path)) {
                    try scans.append(arena, scan);
                }
            },
            .event => |event| {
                if (std.mem.eql(u8, event.root, root_path)) {
                    try events.append(arena, event);
                }
            },
        }
    }

    const shown = if (scans.items.len > limit) scans.items[scans.items.len - limit ..] else scans.items;

    try out.writeAll("{\"scans\":[");

    for (shown, 0..) |scan, index| {
        if (index > 0) {
            try out.writeByte(',');
        }
        try out.print("{{\"ts\":{d},\"bytes\":{d},\"apparent\":{d},\"files\":{d},\"cached\":{}}}", .{
            scan.ts, scan.bytes, scan.apparent, scan.files, scan.cached,
        });
    }

    try out.writeAll("],\"events\":[");

    for (events.items, 0..) |event, index| {
        if (index > 0) {
            try out.writeByte(',');
        }
        try out.writeAll("{\"ts\":");
        try out.print("{d},\"event\":", .{event.ts});
        try writeJsonString(out, event.event);
        try out.writeAll(",\"mode\":");
        try writeJsonString(out, event.mode);
        try out.print(",\"count\":{d},\"bytes_freed\":{d}}}", .{ event.count, event.bytes_freed });
    }

    try out.writeAll("]}");
}

/// `applyClassifyNames` hands the config's `[classify]` names to the
/// classifier, which consults them before its own tables.
fn applyClassifyNames(arena: std.mem.Allocator, settings: *const config.Settings) void {
    if (settings.classify_names.len == 0) {
        return;
    }

    const names = arena.alloc(classify.UserName, settings.classify_names.len) catch {
        return;
    };

    for (settings.classify_names, names) |entry, *slot| {
        slot.* = .{ .name = entry.name, .tag = classify.Tag.fromInt(entry.tag_index) };
    }

    classify.setUserNames(names);
}

/// `recordScanHistory` appends one scan line to the history JSONL: what
/// this root held at this moment, so `diskview history` can chart it.
/// A failed append is silent — history must never break a scan.
fn recordScanHistory(tree: *Tree, cached: bool, elapsed_ms: u64) void {
    if (!app_settings.history_enabled) {
        return;
    }

    const paths = app_paths orelse {
        return;
    };

    const root = tree.root.load(.acquire);
    var host_buf: [256]u8 = undefined;
    const host = platform.nodeName(&host_buf) orelse "";

    const state_file = paths.history_file(std.heap.page_allocator) catch {
        return;
    };
    defer std.heap.page_allocator.free(state_file);

    history_mod.appendScan(
        state_file,
        app_settings.history_rotation_bytes,
        .{
            .ts = unixSeconds(),
            .host = host,
            .root = tree.root_path,
            .bytes = root.bytes.load(.monotonic),
            .apparent = root.apparent.load(.monotonic),
            .files = root.files_count.load(.monotonic),
            .entries = tree.entries_scanned.load(.monotonic),
            .elapsed_ms = elapsed_ms,
            .cached = cached,
        },
    ) catch {};
}

/// `classifyTree` assigns every node a tag: the folder's own name
/// announces it (classify.zig's tables), files go by suffix, and
/// everything unannounced inherits its parent. One pass, O(entries):
/// the walk starts only when the page first asks for tags on a tree
/// version, and `tree.classified` records that it happened.
fn classifyTree(tree: *Tree) void {
    if (tree.classified.swap(true, .acq_rel)) {
        return;
    }

    const Frame = struct { node: *Node, tag: classify.Tag };

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(std.heap.page_allocator);

    const root = tree.root.load(.acquire);
    stack.append(std.heap.page_allocator, .{ .node = root, .tag = .other }) catch {
        tree.classified.store(false, .release);
        return;
    };

    while (stack.pop()) |frame| {
        const node = frame.node;
        const kind = node.kind.load(.monotonic);
        var tag = frame.tag;

        if (kind == .directory or kind == .file) {
            const name = node.name();
            const own = if (kind == .directory)
                classify.userTagFor(name) orelse classify.tagForFolder(name)
            else
                classify.tagForFile(name);

            if (own) |found| {
                tag = found;
            } else if (!classify.inherits(frame.tag)) {
                tag = .other;
            }
        } else if (kind == .mount_point or kind == .unreadable or kind == .skipped) {
            tag = .other;
        }

        node.tag = @intFromEnum(tag);

        var iterator = node.children();

        while (iterator.next()) |child| {
            stack.append(std.heap.page_allocator, .{ .node = child, .tag = tag }) catch {
                // Out of memory mid-walk: the tags set so far stand, the
                // rest stay `other`. The flag stays true so the page has
                // a consistent (partial) view.
                return;
            };
        }
    }
}

/// Per-tag byte and file totals, where every byte counts toward its
/// nearest tagged ancestor: a `code` checkout that holds a `Caches`
/// folder reports those bytes as cache, not code, and the two never
/// double-count. `regionBytes` answers how much of a node's subtree
/// belongs to the node's own tag — everything except the regions its
/// differently-tagged descendants carve out.
const TagTotals = struct {
    bytes: u64 = 0,
    apparent: u64 = 0,
    files: u64 = 0,
};

const TagTotalsFrame = struct { node: *Node, parent_tag: ?classify.Tag };

fn regionBytes(node: *Node, field: enum { bytes, apparent, files }) u64 {
    const node_tag = classify.Tag.fromInt(node.tag);
    var carved: u64 = 0;

    var iterator = node.children();
    while (iterator.next()) |child| {
        const child_tag = classify.Tag.fromInt(child.tag);
        const child_value = switch (field) {
            .bytes => child.bytes.load(.monotonic),
            .apparent => child.apparent.load(.monotonic),
            .files => child.files_count.load(.monotonic),
        };

        if (child_tag != node_tag) {
            // Everything under a differently-tagged child belongs to
            // that tag or one deeper: none of it is the node's own.
            carved += child_value;
        } else {
            // A child of the same tag holds its own region plus what
            // deeper tags carved out of it; only that carved part
            // leaves the node's own.
            carved += child_value -| regionBytes(child, field);
        }
    }

    const node_value = switch (field) {
        .bytes => node.bytes.load(.monotonic),
        .apparent => node.apparent.load(.monotonic),
        .files => node.files_count.load(.monotonic),
    };

    // A live tree's totals move while this walks (a rescan, a removal),
    // so children can momentarily sum to more than their folder says.
    // The region is then nothing, not a panic.
    return node_value -| carved;
}

fn computeTagTotals(tree: *Tree) [config.tag_count]TagTotals {
    var totals: [config.tag_count]TagTotals = @splat(.{});

    var stack: std.ArrayList(TagTotalsFrame) = .empty;
    defer stack.deinit(std.heap.page_allocator);

    const root = tree.root.load(.acquire);

    // The root has no parent, so its own region — everything under it
    // that no deeper tag named — is counted like any other tag's.
    stack.append(std.heap.page_allocator, .{ .node = root, .parent_tag = null }) catch {
        return totals;
    };

    while (stack.pop()) |frame| {
        const node = frame.node;
        const tag = classify.Tag.fromInt(node.tag);
        const index = @intFromEnum(tag);

        if (frame.parent_tag == null or tag != frame.parent_tag.?) {
            totals[index].bytes += regionBytes(node, .bytes);
            totals[index].apparent += regionBytes(node, .apparent);
            totals[index].files += regionBytes(node, .files);
        }

        var iterator = node.children();
        while (iterator.next()) |child| {
            stack.append(std.heap.page_allocator, .{ .node = child, .parent_tag = tag }) catch {
                return totals;
            };
        }
    }

    return totals;
}

/// `writeTagTotalsJson` is the `"tags"` array both `report --json` and
/// `--runonce=json` carry: one row per tag with bytes, apparent size,
/// files, and whether the clean engine may take the tag at all.
fn writeTagTotalsJson(out: *std.Io.Writer, totals: []const TagTotals) !void {
    try out.writeAll("\"tags\":[");
    var first = true;
    for (totals, 0..) |total, index| {
        const tag = classify.Tag.fromInt(@intCast(index));
        if (total.bytes == 0 and total.files == 0) continue;
        if (!first) try out.writeByte(',');
        first = false;
        try out.writeAll("{\"tag\":");
        try writeJsonString(out, tag.name());
        try out.print(",\"bytes\":{d},\"apparent\":{d},\"files\":{d},\"auto_cleanable\":{}}}", .{
            total.bytes,
            total.apparent,
            total.files,
            tag.auto_cleanable(),
        });
    }
    try out.writeAll("]");
}

// ─── The Two-Phase Plan ───────────────────────────────────────────────────
//
// Unattended and careful don't have to be opposites: `clean --plan-out`
// writes the plan a review can read, and `clean --execute plan.json
// --yes` runs exactly what was written — nothing discovered since, and
// only while the policy that produced the plan still hashes the same.
// A plan path that no longer evaluates as a candidate is skipped, not
// forced: the plan is a limit, never an override.

/// `policyFingerprint` hashes the policy file's exact bytes. A plan
/// carries its author's fingerprint, and execution refuses when the
/// file has changed since — the rules the human reviewed are the rules
/// that run.
fn policyFingerprint(policy_path: [:0]const u8) u64 {
    const contents = platform.mapFile(policy_path) catch return 0;
    defer platform.unmapFile(contents);
    return std.hash.Wyhash.hash(0, contents);
}

fn fingerprintHex(fingerprint: u64, buffer: *[16]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{x:0>16}", .{fingerprint}) catch unreachable;
}

const CleanPlan = struct {
    root: []const u8,
    policy_hash: []const u8,
    paths: []const []const u8,
};

/// `readJsonStringAt` reads the JSON string whose opening quote sits at
/// `start`, decoding the escapes `writeJsonString` writes: `\"`,
/// `\\`, and `\uXXXX` for the control bytes.
fn readJsonStringAt(arena: std.mem.Allocator, contents: []const u8, start: usize) !struct { value: []const u8, end: usize } {
    if (start >= contents.len or contents[start] != '"') {
        return error.BadPlan;
    }

    var index = start + 1;
    var out: std.ArrayList(u8) = .empty;

    while (index < contents.len) {
        const byte = contents[index];

        if (byte == '"') {
            return .{ .value = try out.toOwnedSlice(arena), .end = index + 1 };
        }

        if (byte != '\\') {
            try out.append(arena, byte);
            index += 1;
            continue;
        }

        index += 1;
        if (index >= contents.len) return error.BadPlan;

        switch (contents[index]) {
            '"' => try out.append(arena, '"'),
            '\\' => try out.append(arena, '\\'),
            '/' => try out.append(arena, '/'),
            'n' => try out.append(arena, '\n'),
            't' => try out.append(arena, '\t'),
            'r' => try out.append(arena, '\r'),
            'u' => {
                if (index + 4 >= contents.len) return error.BadPlan;
                const hex = std.fmt.parseInt(u16, contents[index + 1 .. index + 5], 16) catch return error.BadPlan;
                if (hex < 0x80) {
                    try out.append(arena, @intCast(hex));
                } else {
                    try out.appendSlice(arena, DisplayedName.replacement);
                }
                index += 4;
            },
            else => return error.BadPlan,
        }

        index += 1;
    }

    return error.BadPlan;
}

/// `parseCleanPlan` reads back what `--plan-out` wrote. The format is
/// ours — one line, fields in a fixed order — so the parser walks it
/// in place, no JSON library.
fn parseCleanPlan(arena: std.mem.Allocator, contents: []const u8) !CleanPlan {
    const root_key = "\"root\":\"";
    const root_at = std.mem.indexOf(u8, contents, root_key) orelse return error.BadPlan;
    const root_str = try readJsonStringAt(arena, contents, root_at + root_key.len - 1);

    const hash_key = "\"policy_hash\":\"";
    const hash_at = std.mem.indexOf(u8, contents, hash_key) orelse return error.BadPlan;
    const hash_str = try readJsonStringAt(arena, contents, hash_at + hash_key.len - 1);

    const list_key = "\"candidates\":[";
    const list_at = std.mem.indexOf(u8, contents, list_key) orelse return error.BadPlan;

    var path_list: std.ArrayList([]const u8) = .empty;
    var index = list_at + list_key.len;

    while (true) {
        const obj_key = "{\"bytes\":";
        const obj_at = std.mem.indexOfPos(u8, contents, index, obj_key) orelse break;

        // bytes: digits, then the comma.
        var cursor = obj_at + obj_key.len;
        const bytes_start = cursor;
        while (cursor < contents.len and contents[cursor] >= '0' and contents[cursor] <= '9') : (cursor += 1) {}
        if (cursor == bytes_start) return error.BadPlan;

        const tag_key = ",\"tag\":\"";
        const tag_at = std.mem.indexOfPos(u8, contents, cursor, tag_key) orelse return error.BadPlan;
        const tag_str = try readJsonStringAt(arena, contents, tag_at + tag_key.len - 1);

        const path_key = ",\"path\":\"";
        const path_at = std.mem.indexOfPos(u8, contents, tag_str.end, path_key) orelse return error.BadPlan;
        const path_str = try readJsonStringAt(arena, contents, path_at + path_key.len - 1);

        // The path is the last field, so its closing quote is followed
        // by the object's `}`.
        if (path_str.end >= contents.len or contents[path_str.end] != '}') {
            return error.BadPlan;
        }

        try path_list.append(arena, path_str.value);
        index = path_str.end + 1;

        if (index < contents.len and contents[index] == ']') {
            break;
        }
    }

    return .{
        .root = root_str.value,
        .policy_hash = hash_str.value,
        .paths = try path_list.toOwnedSlice(arena),
    };
}

/// `writeCleanPlanFile` writes the plan atomically: a scratch file next
/// to the destination, renamed over it, the way snapshots save.
fn writeCleanPlanFile(
    arena: std.mem.Allocator,
    plan_path: []const u8,
    root_path: []const u8,
    ts: i64,
    hash_hex: []const u8,
    mode: config.CleanMode,
    candidates: []const CleanCandidate,
) !void {
    var body: std.Io.Writer.Allocating = .init(arena);
    const w = &body.writer;

    try w.writeAll("{\"root\":");
    try writeJsonString(w, root_path);
    try w.print(",\"ts\":{d},\"policy_hash\":", .{ts});
    try writeJsonString(w, hash_hex);
    try w.print(",\"mode\":\"{s}\",\"candidates\":[", .{@tagName(mode)});

    for (candidates, 0..) |candidate, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"bytes\":{d},\"tag\":", .{candidate.bytes});
        try writeJsonString(w, candidate.tag.name());
        try w.writeAll(",\"path\":");
        try writeJsonString(w, candidate.path);
        try w.writeAll("}");
    }

    try w.writeAll("]}\n");

    const tmp_path = try std.fmt.allocPrintSentinel(arena, "{s}.{d}.tmp", .{ plan_path, platform.processId() }, 0);
    const plan_z = try arena.dupeZ(u8, plan_path);

    _ = platform.removeFile(tmp_path);
    const fd = try platform.createFile(tmp_path);
    defer platform.close(fd);
    errdefer _ = platform.removeFile(tmp_path);

    var buffer: [64 * 1024]u8 = undefined;
    var file_writer: FileWriter = .init(fd, &buffer);
    try file_writer.interface.writeAll(body.written());
    try file_writer.interface.flush();

    try platform.rename(tmp_path, plan_z);
}

// ─── clean ────────────────────────────────────────────────────────────────

const CleanCandidate = struct {
    path: []const u8,
    bytes: u64,
    tag: classify.Tag,
    owner_busy: bool,
    rule: []const u8,
};

fn cmdClean(arena: std.mem.Allocator, init: std.process.Init.Minimal, args: []const [:0]const u8) !void {
    var yes = false;
    var permanent = false;
    var as_json = false;
    var dry_run = false;
    var root_arg: ?[]const u8 = null;
    var policy_arg: ?[]const u8 = null;
    var tags_filter: ?[]const u8 = null;
    var min_age_arg: ?[]const u8 = null;
    var plan_out_arg: ?[]const u8 = null;
    var execute_arg: ?[]const u8 = null;
    var allow_fraction: ?u32 = null;
    var force_permanent = false;
    var index: usize = 0;

    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--yes") or std.mem.eql(u8, arg, "-y")) { yes = true; }
        else if (std.mem.eql(u8, arg, "--dry-run")) { yes = false; dry_run = true; }
        else if (std.mem.eql(u8, arg, "--json")) { as_json = true; }
        else if (std.mem.eql(u8, arg, "--permanent")) { permanent = true; }
        else if (std.mem.eql(u8, arg, "--read-only")) { exitWithError("clean: --read-only disables removal; run clean without it", .{}); }
        else if (std.mem.eql(u8, arg, "--root")) { index += 1; root_arg = args[index]; }
        else if (std.mem.eql(u8, arg, "--policy")) { index += 1; policy_arg = args[index]; }
        else if (std.mem.eql(u8, arg, "--tags")) { index += 1; tags_filter = args[index]; }
        else if (std.mem.eql(u8, arg, "--min-age")) { index += 1; min_age_arg = args[index]; }
        else if (std.mem.eql(u8, arg, "--plan-out")) { index += 1; plan_out_arg = args[index]; }
        else if (std.mem.eql(u8, arg, "--execute")) { index += 1; execute_arg = args[index]; }
        else if (std.mem.eql(u8, arg, "--allow-fraction")) {
            index += 1;
            if (index == args.len) exitWithError("--allow-fraction needs a percentage", .{});
            allow_fraction = std.fmt.parseInt(u32, args[index], 10) catch
                exitWithError("--allow-fraction takes a percentage, not '{s}'", .{args[index]});
        }
        else if (std.mem.eql(u8, arg, "--force-permanent")) { force_permanent = true; }
        else { exitWithError("unknown clean flag '{s}'", .{arg}); }
    }

    if (plan_out_arg != null and execute_arg != null) {
        exitWithError("clean: --plan-out writes a plan and --execute runs one; not at once", .{});
    }

    if (as_json and execute_arg != null) {
        exitWithError("clean: --json describes a plan; --execute reports in plain text", .{});
    }

    const paths = try pathSetFor(arena, init);
    const settings = config.Settings.load(arena, try paths.settings_file(arena)) catch config.Settings{};
    applyClassifyNames(arena, &settings);

    const effective = try effectivePolicy(arena, paths, policy_arg, &settings, "clean");
    const policy = effective.policy;
    const policy_path = effective.path;

    // How to remove: --permanent wins, then a policy file that says
    // permanent (a deliberate line in a file someone reviewed), then
    // the config's mode, then trash.
    const policy_permanent = policy.mode == .permanent;
    const mode: config.CleanMode = if (permanent or policy_permanent) .permanent else settings.clean_mode;

    const home = homeDirectory(init) orelse "/tmp";
    const scan_root = root_arg orelse settings.scan_root orelse home;
    const root_path = platform.realPath(arena, scan_root) catch |err| switch (err) {
        error.FileNotFound => exitWithError("can't clean {s}: it doesn't exist", .{scan_root}),
        else => exitWithError("can't clean {s}: {t}", .{ scan_root, err }),
    };

    if (!isDirOnDisk(root_path)) {
        exitWithError("can't clean {s}: it isn't a folder", .{root_path});
    }

    // The lock keeps two runs — two crons, a cron and a manual run —
    // from interleaving. It is taken after every plain usage error has
    // been answered: std.process.exit skips the cleanup defer, so a run
    // that dies after taking the lock would hold it forever if the file
    // were created earlier. The pid inside lets the next run take the
    // lock over when its owner is gone.
    const lock_path = try paths.lock_file(arena);
    try createParentFolders(lock_path);
    const lock_fd = acquireCleanLock(lock_path) catch {
        printToStderr("diskview: another clean is already running (lock: {s})\n", .{lock_path});
        std.process.exit(1);
    };
    defer {
        platform.close(lock_fd);
        _ = platform.removeFile(lock_path);
    }

    var pid_buf: [16]u8 = undefined;
    const pid_text = std.fmt.bufPrint(&pid_buf, "{d}\n", .{platform.processId()}) catch unreachable;
    _ = platform.write(lock_fd, pid_text) catch {};

    const scan_started = monotonicMs();
    const snapshot_path = try snapshotPath(arena, paths.cache_dir, root_path);
    const gpa = std.heap.smp_allocator;
    const tree = try Tree.create(gpa, root_path, snapshot_path, platform.defaultWorkersCount());
    const previous = previousRoot(tree);
    try tree.createEmptyRoot();

    // The memory `createEmptyRoot` just made is the last one; a loaded
    // snapshot's memory sits before it with a single arena.
    const memory = tree.memories.items[tree.memories.items.len - 1];
    const is_complete = runScan(tree, memory.root, previous, root_path, memory, true, null);

    if (!is_complete) {
        platform.close(lock_fd);
        _ = platform.removeFile(lock_path);
        exitWithError("the scan was interrupted", .{});
    }

    saveSnapshot(tree) catch {};
    classifyTree(tree);

    const elapsed_ms = monotonicMs() - scan_started;

    var candidates: std.ArrayList(CleanCandidate) = .empty;
    var builder = CandidateBuilder{ .arena = arena, .root_path = root_path };
    const root = tree.root.load(.acquire);

    // The age gate: --min-age on the command line wins over everything,
    // the config's [ages] give per-tag gates, and [clean] min-age is the
    // general default. A candidate whose newest write anywhere inside is
    // younger than its tag's gate stays; days is what policies say.
    var cli_min_age: ?u32 = null;
    if (min_age_arg) |arg| {
        const days = config.parseAgeDays(arg) orelse
            exitWithError("bad --min-age '{s}': days, like 7 or 30d", .{arg});
        const seconds: u64 = @as(u64, days) * 86400;
        cli_min_age = @intCast(@min(seconds, @as(u64, std.math.maxInt(u32))));
    }

    try builder.discover(root, &policy, tags_filter, cli_min_age, &settings, @intCast(unixSeconds()), &candidates);

    // ── The Two Phases ──
    //
    // Writing the plan ends the run: nothing was removed, and the
    // fingerprint inside says which policy produced it. Executing one
    // intersects the file with a fresh discovery — a plan path the
    // disk or the policy no longer agrees to is dropped, never forced.
    const fingerprint = policyFingerprint(policy_path);
    var fingerprint_buffer: [16]u8 = undefined;
    const hash_hex = fingerprintHex(fingerprint, &fingerprint_buffer);

    if (plan_out_arg) |plan_out| {
        writeCleanPlanFile(arena, plan_out, root_path, unixSeconds(), hash_hex, mode, candidates.items) catch |err| {
            exitWithError("can't write the plan {s}: {t}", .{ plan_out, err });
        };
        printToStderr("diskview: plan with {d} {s} written to {s}\n", .{ candidates.items.len, plural(candidates.items.len, "candidate"), plan_out });
        printToStderr("diskview: review it, then run: diskview clean --execute {s} --yes\n", .{plan_out});
        return;
    }

    if (execute_arg) |plan_file| {
        const plan_z = try arena.dupeZ(u8, plan_file);
        const contents = platform.mapFile(plan_z) catch {
            exitWithError("can't read the plan {s}", .{plan_file});
        };
        defer platform.unmapFile(contents);

        const plan = parseCleanPlan(arena, contents) catch {
            exitWithError("{s} is not a plan diskview wrote", .{plan_file});
        };

        if (!std.mem.eql(u8, plan.policy_hash, hash_hex)) {
            exitWithError("the policy changed since {s} was written; write the plan again with --plan-out", .{plan_file});
        }

        if (!std.mem.eql(u8, plan.root, root_path)) {
            exitWithError("the plan is for root {s}, not {s}", .{ plan.root, root_path });
        }

        var kept: std.ArrayList(CleanCandidate) = .empty;
        for (candidates.items) |candidate| {
            for (plan.paths) |plan_path| {
                if (std.mem.eql(u8, plan_path, candidate.path)) {
                    try kept.append(arena, candidate);
                    break;
                }
            }
        }

        const dropped = plan.paths.len - kept.items.len;
        printToStderr("diskview: plan {s}: {d} {s}, {d} still candidates, {d} dropped (changed, aged, or refused since)\n", .{
            plan_file,
            plan.paths.len,
            plural(plan.paths.len, "path"),
            kept.items.len,
            dropped,
        });

        if (kept.items.len == 0) {
            printToStderr("diskview: nothing from the plan is left to remove\n", .{});
            return;
        }

        candidates.clearRetainingCapacity();
        try candidates.appendSlice(arena, kept.items);
    }

    // ── Blast Radius ──
    //
    // A plan that would take more of the tree than [clean]
    // max-fraction allows is a policy that matched too much, not a
    // cleanup: it refuses unless this run says so with --allow-fraction.
    var planned_bytes: u64 = 0;
    for (candidates.items) |candidate| {
        if (!candidate.owner_busy) {
            planned_bytes += candidate.bytes;
        }
    }

    const tree_total = root.bytes.load(.monotonic);
    const fraction_limit = if (allow_fraction) |limit| limit else settings.clean_max_fraction;

    // Small trees are exempt: there a cache legitimately is most of
    // what was asked about. One GiB is where a runaway policy starts
    // to matter.
    const blast_radius_min_bytes: u64 = 1 << 30;

    if (fraction_limit > 0 and tree_total >= blast_radius_min_bytes and planned_bytes * 100 / tree_total > fraction_limit) {
        exitWithError(
            "the plan would take {d}% of {s} ({d} bytes of {d}); [clean] max-fraction is {d}% — check the policy, or pass --allow-fraction {d}",
            .{ planned_bytes * 100 / tree_total, root_path, planned_bytes, tree_total, fraction_limit, planned_bytes * 100 / tree_total },
        );
    }

    // ── Permanent, Unattended ──
    //
    // `--permanent --yes` with nobody watching is forever. It takes a
    // deliberate line in the config file (mode = permanent), or this
    // run's explicit --force-permanent; a terminal still asks.
    if (mode == .permanent and yes and !platform.stdinIsTty() and
        settings.clean_mode != .permanent and !policy_permanent and !force_permanent)
    {
        exitWithError("refusing --permanent --yes unattended: set [clean] mode = permanent in the config file, or pass --force-permanent", .{});
    }

    if (as_json) {
        var body: std.Io.Writer.Allocating = .init(arena);
        const w = &body.writer;
        try w.print("{{\"root\":", .{});
        try writeJsonString(w, root_path);
        try w.print(",\"elapsed_ms\":{d},\"candidates\":[", .{elapsed_ms});
        for (candidates.items, 0..) |candidate, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"path\":");
            try writeJsonString(w, candidate.path);
            try w.print(",\"bytes\":{d},\"tag\":", .{candidate.bytes});
            try writeJsonString(w, candidate.tag.name());
            try w.print(",\"owner_busy\":{},\"rule\":", .{candidate.owner_busy});
            try writeJsonString(w, candidate.rule);
            try w.writeAll("}");
        }
        try w.writeAll("]}\n");
        try writeAll(1, body.written());
        return;
    }

    var body: std.Io.Writer.Allocating = .init(arena);
    const out = &body.writer;
    var total: u64 = 0;
    var busy_count: usize = 0;

    try out.print("clean {s}\n", .{root_path});
    try out.print("  scan: {d} ms\n\n", .{elapsed_ms});
    try out.print("  mode: {s}\n\n", .{@tagName(mode)});

    if (candidates.items.len == 0) {
        try out.writeAll("  nothing to clean\n");
        try writeAll(1, body.written());
        return;
    }

    for (candidates.items) |candidate| {
        if (candidate.owner_busy) {
            busy_count += 1;
            try out.print("  SKIP (running) {s}\n", .{candidate.path});
        } else {
            total += candidate.bytes;
            try out.writeAll("  ");
            try humanSizeInto(out, candidate.bytes);
            try out.print("  [{s}] {s}\n", .{ candidate.tag.name(), candidate.path });
        }
    }

    try out.print("\n  {d} {s}, ", .{ candidates.items.len, plural(candidates.items.len, "candidate") });
    try humanSizeInto(out, total);
    try out.writeAll(" reclaimable");
    if (busy_count > 0) try out.print(", {d} {s} (running)", .{ busy_count, plural(busy_count, "skipped") });
    try out.writeAll("\n\n");

    // A dry run is the plan and nothing else: it asks for no
    // confirmation, because there is nothing to confirm.
    if (dry_run) {
        try out.writeAll("  dry run — nothing was removed\n");
        try writeAll(1, body.written());
        return;
    }

    if (!yes) {
        if (platform.stdinIsTty()) {
            try out.writeAll("Proceed? [y/N] ");
            try writeAll(1, body.written());
            var answer_buf: [64]u8 = undefined;
            const answer = platform.readStdinLine(&answer_buf) orelse "";
            const confirmed = std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
            if (!confirmed) {
                printToStderr("diskview: aborted\n", .{});
                return;
            }
        } else {
            printToStderr("diskview: refusing to clean without --yes on non-tty (pass --yes to confirm)\n", .{});
            platform.close(lock_fd);
            _ = platform.removeFile(lock_path);
            std.process.exit(2);
        }
    }

    const guard = try arena.create(removal.Guard);
    guard.* = .{
        .root_path = "/",
        .home_path = homeDirectory(init),
        .mount = platform.Mount.of(platform.statPath("/") orelse {
            exitWithError("can't stat the filesystem root", .{});
        }),
    };

    var ok_count: u64 = 0;
    var freed: u64 = 0;
    var failures: usize = 0;
    const verb: []const u8 = if (mode == .permanent) "deleted" else "trashed";

    for (candidates.items) |candidate| {
        if (candidate.owner_busy) continue;
        const candidate_z = try arena.dupeZ(u8, candidate.path);
        var refusal: ?removal.Refusal = null;

        if (mode == .permanent) {
            removal.deletePermanently(arena, guard, candidate_z, &refusal) catch {};
        } else {
            _ = removal.moveToTrash(arena, guard, candidate_z, &refusal) catch {};
        }

        if (refusal == null) {
            ok_count += 1;
            freed += candidate.bytes;
            printToStderr("diskview: {s} {s}\n", .{ candidate.path, verb });
        } else {
            failures += 1;
            printToStderr("diskview: FAILED {s}: {s}\n", .{ candidate.path, refusal.?.text() });
        }
    }

    var host_buf: [256]u8 = undefined;
    const host = platform.nodeName(&host_buf) orelse "";
    const state_file = try paths.history_file(arena);

    history_mod.appendEvent(state_file, settings.history_rotation_bytes, .{
        .ts = unixSeconds(), .host = host, .event = "clean", .root = root_path,
        .mode = @tagName(mode), .count = ok_count, .bytes_freed = freed,
    }) catch {};

        var size_buffer: [32]u8 = undefined;
        printToStderr("diskview: {s} {d} {s}, {s} freed\n", .{ verb, ok_count, plural(ok_count, "path"), humanSizeText(&size_buffer, freed) });

    if (failures > 0) std.process.exit(1);
}

/// `acquireCleanLock` creates the clean lock file, refusing when another
/// run holds it — unless what holds it is dead: a lock file whose pid
/// names no living process was left by a crashed run and is taken over.
/// A lock can leak despite the ordering above (a kill -9 mid-scan), so
/// the takeover is what keeps one bad run from blocking every later one.
fn acquireCleanLock(lock_path: [*:0]const u8) error{ Locked }!i32 {
    const first = platform.createFile(lock_path) catch {
        if (!cleanLockIsStale(lock_path)) return error.Locked;
        _ = platform.removeFile(lock_path);
        return platform.createFile(lock_path) catch error.Locked;
    };
    return first;
}

fn cleanLockIsStale(lock_path: [*:0]const u8) bool {
    const contents = platform.mapFile(lock_path) catch return false;
    defer platform.unmapFile(contents);
    const pid = std.fmt.parseInt(i32, std.mem.trim(u8, contents, " \n\r\t"), 10) catch return false;
    if (pid <= 0) return false; // Not a pid ours: not provably stale.
    return !platform.pidAlive(pid);
}

const CandidateBuilder = struct {
    arena: std.mem.Allocator,
    root_path: []const u8,

    const Frame = struct { node: *Node, path: []const u8, tag: classify.Tag };

    fn discover(
        builder: *CandidateBuilder,
        root: *Node,
        policy: *const config.Policy,
        tags_filter: ?[]const u8,
        cli_min_age: ?u32,
        settings: *const config.Settings,
        now_seconds: u64,
        candidates: *std.ArrayList(CleanCandidate),
    ) !void {
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(std.heap.page_allocator);
        const root_tag = classify.Tag.other;
        stack.append(std.heap.page_allocator, .{ .node = root, .path = builder.root_path, .tag = root_tag }) catch return;

        while (stack.pop()) |frame| {
            const kind = frame.node.kind.load(.monotonic);
            if (kind != .directory) continue;

            const tag = classify.Tag.fromInt(frame.node.tag);

            if (frame.node != root) {
                // A protected store is never descended: nothing under
                // ~/.ollama or ~/.ssh is a candidate, however tagged.
                if (classify.neverTouch(frame.path)) {
                    continue;
                }

                const tags_match = if (tags_filter) |tf| tagsContain(tf, tag.name()) or (cacheDirTagged(builder.arena, frame.path) and tagsContain(tf, "cache")) else true;

                // The tag as the cleanup engine sees it: a folder that
                // carries a CACHEDIR.TAG marker is a cache whatever its
                // name says, and a generically named build folder is
                // build output only beside a project manifest.
                var effective = tag;
                var rule_tag = tag.name();
                var proven = true;

                if (!effective.auto_cleanable() and cacheDirTagged(builder.arena, frame.path)) {
                    effective = .cache;
                    rule_tag = "cachedir.tag";
                }

                if (effective.auto_cleanable() and classify.needsManifest(baseName(frame.path))) {
                    proven = hasManifest(builder.arena, parentPath(frame.path) orelse frame.path);
                }

                // The gate for this candidate: the command line's
                // --min-age, else the policy file's min-age, else the
                // tag's own [ages] gate, else the general min-age. A
                // node's mtime is the newest write anywhere inside it
                // (the scan fetch-maxes upward), so one recent file
                // keeps the whole folder. A folder with no date at all
                // is not provably old, and old is what min-age asks for.
                const min_age_seconds = cli_min_age orelse
                    (if (policy.min_age_seconds > 0) policy.min_age_seconds else settings.minAgeFor(@intFromEnum(effective)));
                const old_enough = if (min_age_seconds == 0)
                    true
                else blk: {
                    const newest: u64 = frame.node.mtime.load(.monotonic);
                    if (newest == 0) break :blk false;
                    break :blk (now_seconds - newest) >= min_age_seconds;
                };

                if (proven and old_enough and effective.auto_cleanable() and tags_match and policy.allows(frame.path, effective.name())) {
                    // Two folders are opened rather than taken. A cache
                    // folder that holds other folders — ~/.cache, a
                    // browser's Caches — is a shelf of separate tools'
                    // caches: each is judged on its own age and owner,
                    // and the shelf itself stays where the tools expect
                    // it. And any candidate with a protected store
                    // beneath it is opened so that store is passed over
                    // while its neighbours go.
                    const is_shelf = effective == .cache and hasSubfolder(frame.node);
                    const hides_store = !is_shelf and subtreeHidesStore(builder.arena, frame.node, frame.path);

                    if (!is_shelf and !hides_store) {
                        const owner = probe.ownerFor(builder.arena, frame.path) catch null;
                        const busy = if (owner) |o| probe.ownerBusy(o) else false;

                        try candidates.append(builder.arena, .{
                            .path = try builder.arena.dupe(u8, frame.path),
                            .bytes = frame.node.bytes.load(.monotonic),
                            .tag = effective, .owner_busy = busy,
                            .rule = try std.fmt.allocPrint(builder.arena, "{s}:{s}", .{ if (std.mem.eql(u8, rule_tag, "cachedir.tag")) "marker" else "tag", rule_tag }),
                        });
                        continue;
                    }
                }
            }

            var iterator = frame.node.children();
            while (iterator.next()) |child| {
                const child_path = try std.fmt.allocPrint(builder.arena, "{s}/{s}", .{ frame.path, child.name() });
                stack.append(std.heap.page_allocator, .{ .node = child, .path = child_path, .tag = classify.Tag.fromInt(child.tag) }) catch return;
            }
        }
    }
};

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// `cacheDirTagged` tells whether the folder at `dir_path` carries a
/// CACHEDIR.TAG file — the convention that names a cache directory
/// whatever it is called. Checked here, at cleanup time, so the scan
/// never pays for it.
fn cacheDirTagged(arena: std.mem.Allocator, dir_path: []const u8) bool {
    const marker = std.fmt.allocPrintSentinel(
        arena,
        "{s}/" ++ classify.cachedir_tag,
        .{dir_path},
        0,
    ) catch {
        return false;
    };

    const status = platform.statPath(marker) orelse {
        return false;
    };
    return !status.is_folder;
}

/// `hasManifest` tells whether the folder at `dir_path` holds a project
/// manifest: the proof that a `build` or `target` beside it is output
/// rather than a folder that merely shares the name.
fn hasManifest(arena: std.mem.Allocator, dir_path: []const u8) bool {
    for (classify.manifest_names) |name| {
        const candidate = std.fmt.allocPrintSentinel(
            arena,
            "{s}/{s}",
            .{ dir_path, name },
            0,
        ) catch {
            return false;
        };

        if (platform.statPath(candidate)) |status| {
            if (!status.is_folder) {
                return true;
            }
        }
    }

    return false;
}

/// `hasSubfolder` tells whether a folder holds a folder that was listed
/// — not a mount point, a skipped or an unreadable one, which are shown
/// as single nodes.
fn hasSubfolder(node: *Node) bool {
    var iterator = node.children();
    while (iterator.next()) |child| {
        if (child.kind.load(.monotonic) == .directory) {
            return true;
        }
    }

    return false;
}

/// `subtreeHidesStore` tells whether a protected store sits anywhere
/// beneath `node` — the reason a candidate is opened instead of taken
/// whole. It walks only the candidates that passed every other check.
fn subtreeHidesStore(arena: std.mem.Allocator, node: *Node, path: []const u8) bool {
    var iterator = node.children();
    while (iterator.next()) |child| {
        const child_path = std.fmt.allocPrint(arena, "{s}/{s}", .{ path, child.name() }) catch {
            return true; // Uncheckable is not safe.
        };

        if (classify.neverTouch(child_path)) {
            return true;
        }

        if (child.kind.load(.monotonic) == .directory and subtreeHidesStore(arena, child, child_path)) {
            return true;
        }
    }

    return false;
}

fn tagsContain(tags_value: []const u8, tag_name: []const u8) bool {
    var tags = std.mem.tokenizeScalar(u8, tags_value, ',');
    while (tags.next()) |tag| {
        if (std.mem.eql(u8, std.mem.trim(u8, tag, " \t"), tag_name)) return true;
    }
    return false;
}

/// `parseSpanSeconds` reads a span like `7d`, `24h`, `30m`, or a bare
/// number of seconds — the vocabulary `--since` speaks.
fn parseSpanSeconds(value: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) {
        return null;
    }

    const multipliers = [_]struct { suffix: u8, seconds: u64 }{
        .{ .suffix = 'd', .seconds = 86400 },
        .{ .suffix = 'h', .seconds = 3600 },
        .{ .suffix = 'm', .seconds = 60 },
        .{ .suffix = 's', .seconds = 1 },
    };

    const last = trimmed[trimmed.len - 1];
    for (multipliers) |mult| {
        if (last == mult.suffix) {
            const count = std.fmt.parseInt(u64, trimmed[0 .. trimmed.len - 1], 10) catch return null;
            return count *| mult.seconds;
        }
    }

    return std.fmt.parseInt(u64, trimmed, 10) catch null;
}

/// `writeCsvField` quotes a field the way CSV needs when it isn't
/// plainly a number: paths carry commas and quotes on real disks.
fn writeCsvField(out: *std.Io.Writer, field: []const u8) !void {
    var needs_quotes = false;
    for (field) |byte| {
        if (byte == ',' or byte == '"' or byte == '\n') {
            needs_quotes = true;
            break;
        }
    }

    if (!needs_quotes) {
        try out.writeAll(field);
        return;
    }

    try out.writeByte('"');
    for (field) |byte| {
        if (byte == '"') {
            try out.writeAll("\"\"");
        } else {
            try out.writeByte(byte);
        }
    }
    try out.writeByte('"');
}

fn cmdHistory(arena: std.mem.Allocator, init: std.process.Init.Minimal, args: []const [:0]const u8) !void {
    // `history verify` checks the log's hash chain: every line carries
    // a hash of the one before it, so an edited or inserted line shows.
    if (args.len > 0 and std.mem.eql(u8, args[0], "verify")) {
        const paths = try pathSetFor(arena, init);
        const file = try paths.history_file(arena);
        const contents = platform.mapFile(file) catch {
            printToStderr("diskview: no history yet at {s}\n", .{file});
            return;
        };

        const result = history_mod.verifyChain(contents);
        if (result.broken_at) |line| {
            printToStderr("diskview: {s}: BROKEN — line {d} of {d} does not follow from the one before it (edited, inserted, or written by another tool)\n", .{ file, line, result.lines });
            std.process.exit(1);
        }

        printToStderr("diskview: {s}: {d} lines, chain intact\n", .{ file, result.lines });
        return;
    }

    var filter_root: ?[]const u8 = null;
    var as_json = false;
    var want_spark = false;
    var as_csv = false;
    var last: usize = 0;
    var since_seconds: u64 = 0;

    var index: usize = 0;

    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, arg, "--spark")) {
            want_spark = true;
        } else if (std.mem.eql(u8, arg, "--csv")) {
            as_csv = true;
        } else if (std.mem.eql(u8, arg, "--last")) {
            index += 1;

            if (index == args.len) {
                exitWithError("--last needs a number", .{});
            }

            last = std.fmt.parseInt(usize, args[index], 10) catch {
                exitWithError("--last takes a number, not '{s}'", .{args[index]});
            };
        } else if (std.mem.eql(u8, arg, "--since")) {
            index += 1;

            if (index == args.len) {
                exitWithError("--since needs a span, like 7d or 24h", .{});
            }

            since_seconds = parseSpanSeconds(args[index]) orelse {
                exitWithError("--since takes a span like 7d, 24h or 30m, not '{s}'", .{args[index]});
            };
        } else if (std.mem.startsWith(u8, arg, "-")) {
            exitWithError("unknown history flag '{s}'", .{arg});
        } else {
            filter_root = arg;
        }
    }

    const paths = try pathSetFor(arena, init);
    const file = try paths.history_file(arena);

    if (filter_root) |raw| {
        // Whatever form the caller typed, compare against the real path
        // the way scans recorded it.
        filter_root = platform.realPath(arena, raw) catch raw;
    }

    const records_all = history_mod.loadAll(arena, file) catch |err| switch (err) {
        error.OpenFailed => {
            printToStderr("diskview: no history yet at {s}\n", .{file});
            return;
        },
        else => return err,
    };
    defer history_mod.freeRecords(arena, records_all);

    var scans: std.ArrayList(history_mod.ScanRecord) = .empty;
    var events: std.ArrayList(history_mod.EventRecord) = .empty;

    const cutoff: i64 = if (since_seconds > 0) unixSeconds() - @as(i64, @intCast(since_seconds)) else 0;

    for (records_all) |record| {
        switch (record) {
            .scan => |scan| {
                if (scan.ts < cutoff) {
                    continue;
                }
                if (filter_root) |root| {
                    if (!std.mem.eql(u8, scan.root, root)) {
                        continue;
                    }
                }
                try scans.append(arena, scan);
            },
            .event => |event| {
                if (event.ts < cutoff) {
                    continue;
                }
                if (filter_root) |root| {
                    if (!std.mem.eql(u8, event.root, root)) {
                        continue;
                    }
                }
                try events.append(arena, event);
            },
        }
    }

    if (as_csv) {
        // Scripts and spreadsheets: one header, one row per scan; the
        // clean events follow as their own rows.
        var body: std.Io.Writer.Allocating = .init(arena);
        const w = &body.writer;

        try w.writeAll("kind,ts,root,bytes,apparent,files,elapsed_ms\n");
        for (scans.items) |scan| {
            try w.print("scan,{d},", .{scan.ts});
            try writeCsvField(w, scan.root);
            try w.print(",{d},{d},{d},{d}\n", .{ scan.bytes, scan.apparent, scan.files, scan.elapsed_ms });
        }
        for (events.items) |event| {
            try w.print("event,{d},", .{event.ts});
            try writeCsvField(w, event.root);
            try w.print(",{d},0,0,0\n", .{event.bytes_freed});
        }

        try writeAll(1, body.written());
        return;
    }

    if (as_json) {
        var body: std.Io.Writer.Allocating = .init(arena);
        const w = &body.writer;

        for (scans.items) |scan| {
            try w.print("{{\"ts\":{d},\"root\":", .{scan.ts});
            try writeJsonString(w, scan.root);
            try w.print(",\"bytes\":{d},\"apparent\":{d},\"files\":{d},\"entries\":{d},\"elapsed_ms\":{d},\"cached\":{}}}\n", .{
                scan.bytes, scan.apparent, scan.files, scan.entries, scan.elapsed_ms, scan.cached,
            });
        }

        for (events.items) |event| {
            try w.print("{{\"ts\":{d},\"event\":", .{event.ts});
            try writeJsonString(w, event.event);
            try w.writeAll(",\"root\":");
            try writeJsonString(w, event.root);
            try w.print(",\"mode\":", .{});
            try writeJsonString(w, event.mode);
            try w.print(",\"count\":{d},\"bytes_freed\":{d}}}\n", .{ event.count, event.bytes_freed });
        }

        try writeAll(1, body.written());
        return;
    }

    // The table: scans with their delta from the previous scan of the
    // same root, and removal events listed under the table.
    const shown_scans = if (last == 0) scans.items else scans.items[scans.items.len -| last..];

    var body: std.Io.Writer.Allocating = .init(arena);
    const out = &body.writer;

    if (shown_scans.len == 0) {
        try out.writeAll("no scans recorded yet; run diskview --runonce or the UI first\n");
        try writeAll(1, body.written());
        return;
    }

    try out.writeAll("  when (UTC)          size        delta      files  note\n");

    var previous_bytes: ?u64 = null;

    for (shown_scans) |scan| {
        try writeUtc(out, scan.ts);
        try out.writeAll("  ");

        try humanSizeInto(out, scan.bytes);

        if (previous_bytes) |previous| {
            if (scan.bytes > previous) {
                try out.writeAll("  ");
                try humanSizeInto(out, scan.bytes - previous);
                try out.writeAll(" up   ");
            } else if (scan.bytes < previous) {
                try out.writeAll("  ");
                try humanSizeInto(out, previous - scan.bytes);
                try out.writeAll(" down ");
            } else {
                try out.writeAll("  (same)      ");
            }
        } else {
            try out.writeAll("              ");
        }

        try out.print("  {d:>9}  {s}{s}\n", .{
            scan.files,
            if (scan.cached) "snapshot" else "",
            if (scan.files == 0) " (empty)" else "",
        });

        previous_bytes = scan.bytes;
    }

    if (events.items.len > 0) {
        try out.writeAll("\n  removals:\n");

        for (events.items) |event| {
            try out.writeAll("  ");
            try writeUtc(out, event.ts);
            try out.print("  {s} of {d} {s} · ", .{ event.mode, event.count, plural(event.count, "path") });
            try humanSizeInto(out, event.bytes_freed);
            try out.print(" freed ({s})\n", .{event.root});
        }
    }

    if (want_spark) {
        try out.writeAll("\n  size over time:  ");
        try writeSpark(out, shown_scans);
        try out.writeByte('\n');
    }

    try writeAll(1, body.written());
}

/// `writeUtc` renders unix seconds as YYYY-MM-DD HH:MM, always in UTC:
/// a history table that guesses timezones on a server lies; one that
/// says UTC is at least consistent.
fn writeUtc(out: *std.Io.Writer, ts: i64) !void {
    const seconds: u64 = if (ts < 0) 0 else @intCast(ts);

    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = seconds };
    const epoch_day = epoch_secs.getEpochDay();
    const day_seconds = epoch_secs.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    try out.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
    });
}

fn humanSizeInto(out: *std.Io.Writer, value: u64) !void {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };

    var size: f64 = @floatFromInt(value);
    var unit: usize = 0;

    while (size >= 1024 and unit < units.len - 1) {
        size /= 1024;
        unit += 1;
    }

    if (unit == 0) {
        try out.print("{d} B", .{value});
    } else {
        try out.print("{d:.1} {s}", .{ size, units[unit] });
    }
}

/// `writeSpark` renders the sizes as a Unicode bar line: one block per
/// scan, scaled between the smallest and the largest.
fn writeSpark(out: *std.Io.Writer, scans: []const history_mod.ScanRecord) !void {
    const blocks = [_][]const u8{ "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };

    if (scans.len == 0) {
        return;
    }

    var min: u64 = std.math.maxInt(u64);
    var max: u64 = 0;

    for (scans) |scan| {
        min = @min(min, scan.bytes);
        max = @max(max, scan.bytes);
    }

    for (scans) |scan| {
        var level: usize = 0;

        if (max > min) {
            const scaled = (scan.bytes - min) * (blocks.len - 1) / (max - min);
            level = @intCast(scaled);
        }

        try out.writeAll(blocks[level]);
    }
}

/// `previousRoot` loads the last scan's snapshot, for an incremental
/// scan to reuse: the tree it returns stays valid until the scan that
/// replaced it is published. Null when there is none.
fn previousRoot(tree: *Tree) ?*Node {
    if (!scan_incremental) {
        return null;
    }

    if (loadSnapshot(tree)) {
        return tree.root.load(.acquire);
    } else |_| {
        return null;
    }
}

// ─── report ───────────────────────────────────────────────────────────────

/// `diskview report` answers "where is the space, and how much can a
/// clean have back" without a browser: per-tag byte totals from one
/// scan, report-only kinds and auto-cleanable kinds side by side. The
/// scan is a real scan — the same one `--runonce` makes — and it feeds
/// the history log like any other.
fn cmdReport(arena: std.mem.Allocator, init: std.process.Init.Minimal, args: []const [:0]const u8) !void {
    var root_arg: ?[]const u8 = null;
    var as_json = false;
    var index: usize = 0;

    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, arg, "--root")) {
            index += 1;
            root_arg = args[index];
        } else {
            exitWithError("unknown report flag '{s}'", .{arg});
        }
    }

    const paths = try pathSetFor(arena, init);
    const settings = config.Settings.load(arena, try paths.settings_file(arena)) catch config.Settings{};
    applyClassifyNames(arena, &settings);
    const home = homeDirectory(init) orelse "/tmp";
    const scan_root = root_arg orelse settings.scan_root orelse home;
    const root_path = platform.realPath(arena, scan_root) catch |err| switch (err) {
        error.FileNotFound => exitWithError("can't report {s}: it doesn't exist", .{scan_root}),
        else => exitWithError("can't report {s}: {t}", .{ scan_root, err }),
    };

    if (!isDirOnDisk(root_path)) {
        exitWithError("can't report {s}: it isn't a folder", .{root_path});
    }

    installExitHandlers();

    const scan_started = monotonicMs();
    const snapshot_path = try snapshotPath(arena, paths.cache_dir, root_path);
    const gpa = std.heap.smp_allocator;
    const tree = try Tree.create(gpa, root_path, snapshot_path, platform.defaultWorkersCount());
    const previous = previousRoot(tree);
    try tree.createEmptyRoot();

    // The memory `createEmptyRoot` just made is the last one; a loaded
    // snapshot's memory sits before it with a single arena.
    const memory = tree.memories.items[tree.memories.items.len - 1];
    const is_complete = runScan(tree, memory.root, previous, root_path, memory, true, null);

    if (!is_complete) {
        exitWithError("the scan was interrupted", .{});
    }

    saveSnapshot(tree) catch {};
    classifyTree(tree);
    const elapsed_ms = monotonicMs() - scan_started;

    recordScanHistory(tree, false, elapsed_ms);

    const totals = computeTagTotals(tree);
    const root = tree.root.load(.acquire);
    const total_bytes = root.bytes.load(.monotonic);

    var body: std.Io.Writer.Allocating = .init(arena);
    const out = &body.writer;

    if (as_json) {
        try out.print("{{\"root\":", .{});
        try writeJsonString(out, root_path);
        try out.print(",\"bytes\":{d},\"apparent\":{d},\"files\":{d},\"elapsed_ms\":{d},", .{
            total_bytes,
            root.apparent.load(.monotonic),
            root.files_count.load(.monotonic),
            elapsed_ms,
        });
        try writeTagTotalsJson(out, &totals);
        try out.writeAll("}\n");
        try writeAll(1, body.written());
        return;
    }

    try out.print("disk usage by kind — {s}\n", .{root_path});
    try out.print("  scan: {d} ms, ", .{elapsed_ms});
    try humanSizeInto(out, total_bytes);
    try out.print(" in {d} files\n\n", .{root.files_count.load(.monotonic)});

    const Row = struct { name: []const u8, bytes: u64, files: u64, auto: bool };
    var rows: [config.tag_count]Row = undefined;
    var row_count: usize = 0;

    const tag_names = [_][]const u8{ "cache", "build", "logs", "deps", "trash", "models", "code", "docs", "media", "git", "other" };
    for (tag_names, 0..) |name, tag_index| {
        const tag = classify.Tag.fromInt(@intCast(tag_index));
        if (totals[tag_index].bytes == 0 and totals[tag_index].files == 0) continue;
        rows[row_count] = .{ .name = name, .bytes = totals[tag_index].bytes, .files = totals[tag_index].files, .auto = tag.auto_cleanable() };
        row_count += 1;
    }

    sortBy(Row, rows[0..row_count], struct {
        fn lessThan(a: Row, b: Row) bool {
            return a.bytes > b.bytes;
        }
    }.lessThan);

    var reclaimable: u64 = 0;
    for (rows[0..row_count]) |row| {
        try out.writeAll("  ");
        try humanSizeInto(out, row.bytes);
        try out.print("  {d:>5.1}%  {s:<7} {s}\n", .{
            if (total_bytes > 0) @as(f64, @floatFromInt(row.bytes)) / @as(f64, @floatFromInt(total_bytes)) * 100.0 else 0.0,
            row.name,
            if (row.auto) "auto-cleanable" else "report only",
        });
        if (row.auto) reclaimable += row.bytes;
    }

    try out.writeAll("\n  reclaimable (cache, build, logs, deps): ");
    try humanSizeInto(out, reclaimable);
    try out.writeAll("\n  see the plan: diskview clean --json\n");
    try writeAll(1, body.written());
}

// ─── explain ──────────────────────────────────────────────────────────────

/// `tagAlongPath` answers what a path would be tagged, without a scan:
/// walk its components from the root, each name announcing its kind the
/// way `classifyTree` hears it, children inheriting unless they announce
/// their own. The component that named the tag comes back for the
/// report.
fn tagAlongPath(path: []const u8, is_dir: bool) struct { tag: classify.Tag, named_by: []const u8 } {
    var tag = classify.Tag.other;
    var named_by: []const u8 = "";

    var rest = path;

    while (rest.len > 0) {
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const component = rest[0..slash];
        rest = if (slash < rest.len) rest[slash + 1 ..] else "";

        if (component.len == 0) {
            continue; // The leading separator.
        }

        const is_last = rest.len == 0;
        const own = if (is_last and !is_dir)
            classify.tagForFile(component)
        else
            classify.tagForFolder(component);

        if (own) |found| {
            tag = found;
            named_by = component;
        } else if (!classify.inherits(tag)) {
            tag = .other;
        }
    }

    return .{ .tag = tag, .named_by = named_by };
}

/// `diskview explain PATH` is how a policy author debugs: one path, no
/// scan, every layer's verdict on it — the guard, the never-touch list,
/// the policy's allow and deny rules, the owner probe, and the word on
/// what `clean --yes` would do with it. Nothing is removed.
fn cmdExplain(arena: std.mem.Allocator, init: std.process.Init.Minimal, args: []const [:0]const u8) !void {
    if (args.len == 0) {
        exitWithError("usage: diskview explain PATH...", .{});
    }

    const paths = try pathSetFor(arena, init);
    const settings = config.Settings.load(arena, try paths.settings_file(arena)) catch config.Settings{};
    const effective = try effectivePolicy(arena, paths, null, &settings, "explain");
    const policy = effective.policy;

    const home = homeDirectory(init);
    const guard = try arena.create(removal.Guard);
    guard.* = .{
        .root_path = "/",
        .home_path = home,
        .mount = platform.Mount.of(platform.statPath("/") orelse {
            exitWithError("can't stat the filesystem root", .{});
        }),
    };

    var body: std.Io.Writer.Allocating = .init(arena);
    const out = &body.writer;

    for (args) |raw| {
        try out.print("{s}\n", .{raw});

        const resolved = platform.realPath(arena, raw) catch |err| switch (err) {
            error.FileNotFound => {
                try out.writeAll("  on disk:    not found (nothing to explain)\n\n");
                continue;
            },
            else => {
                try out.print("  on disk:    unreadable: {t}\n\n", .{err});
                continue;
            },
        };

        const status = platform.statPath(resolved);
        const is_dir = if (status) |s| s.is_folder else true;

        try out.writeAll("  on disk:    ");
        if (status) |s| {
            if (s.is_folder) {
                // A folder's own size is its directory entry, a few KiB,
                // which would read as nonsense next to what it holds.
                try out.writeAll("folder (its contents aren't measured: explain doesn't scan)\n");
            } else {
                try out.writeAll("file, ");
                try humanSizeInto(out, s.size);
                try out.writeAll("\n");
            }
        } else {
            try out.writeAll("present but unreadable\n");
        }

        const named = tagAlongPath(resolved, is_dir);
        try out.print("  tag:        {s}", .{named.tag.name()});
        if (named.named_by.len > 0) {
            try out.print(" (named by \"{s}\")", .{named.named_by});
        } else {
            try out.writeAll(" (nothing in the path names a kind)");
        }
        if (named.tag.auto_cleanable()) {
            try out.writeAll(", auto-cleanable");
        }
        try out.writeAll("\n");

        var refused = false;

        if (classify.neverTouch(resolved)) {
            try out.writeAll("  never-touch: YES — no policy reaches this store\n");
            refused = true;
        } else {
            try out.writeAll("  never-touch: no\n");
        }

        var refusal: ?removal.Refusal = null;
        if (!classify.neverTouch(resolved)) {
            refusal = guard.checkAnywhere(resolved, is_dir, false);
        }
        if (refusal) |r| {
            try out.print("  guard:      REFUSED — {s}\n", .{r.text()});
            refused = true;
        } else {
            try out.writeAll("  guard:      no objection\n");
        }

        const tag_name = named.tag.name();
        if (policy.denies(resolved, tag_name)) {
            try out.writeAll("  policy:     DENIED (a deny rule matches)\n");
            refused = true;
        } else if (policy.allows(resolved, tag_name)) {
            if (named.tag.auto_cleanable()) {
                try out.print("  policy:     allowed (tag {s} is in the allow rules)\n", .{tag_name});
            } else {
                try out.print("  policy:     tag {s} matched, but it is report-only — clean never takes it on its own\n", .{tag_name});
                refused = true;
            }
        } else {
            try out.writeAll("  policy:     not allowed (no rule matches this path or tag)\n");
            refused = true;
        }

        // The two checks `clean` makes beyond the policy. A generically
        // named build folder is checked here; the age gate needs the
        // folder's newest write, which only a scan measures.
        if (!refused and named.tag.auto_cleanable() and classify.needsManifest(baseName(resolved))) {
            if (hasManifest(arena, parentPath(resolved) orelse resolved)) {
                try out.writeAll("  manifest:   a project manifest sits beside it\n");
            } else {
                try out.writeAll("  manifest:   none beside it — clean treats a build folder without one as an ordinary folder\n");
                refused = true;
            }
        }

        if (!refused) {
            const gate = if (policy.min_age_seconds > 0) policy.min_age_seconds else settings.minAgeFor(@intFromEnum(named.tag));
            if (gate > 0) {
                try out.print("  age gate:   {d}d for {s} — not checked here; explain doesn't measure the folder's newest write\n", .{ gate / 86400, named.tag.name() });
            }
        }

        const owner = probe.ownerFor(arena, resolved) catch null;
        if (owner) |o| {
            const busy = probe.ownerBusy(o);
            if (busy) {
                try out.writeAll("  owner:      its app is running — a candidate would be SKIPPED\n");
            } else {
                try out.writeAll("  owner:      known, not running\n");
            }
        } else {
            try out.writeAll("  owner:      no known app owns this path\n");
        }

        if (refused) {
            try out.writeAll("  verdict:    clean would leave it alone\n\n");
        } else {
            try out.writeAll("  verdict:    a candidate for clean — it goes when the age gate (if any) is met and the plan is confirmed\n\n");
        }
    }

    try writeAll(1, body.written());
}

fn cmdConfig(arena: std.mem.Allocator, init: std.process.Init.Minimal, args: []const [:0]const u8) !void {
    const paths = try pathSetFor(arena, init);

    // `config --check` parses the settings file and names every key it
    // would ignore — the typo report the silent parser never gives.
    var as_check = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) {
            as_check = true;
        } else {
            exitWithError("unknown config flag '{s}'", .{arg});
        }
    }

    const settings_path = try paths.settings_file(arena);
    const contents = blk: {
        break :blk platform.mapFile(settings_path) catch {
            if (as_check) {
                printToStderr("diskview: no settings file at {s} — nothing to check\n", .{settings_path});
                return;
            }
            break :blk "";
        };
    };

    if (as_check) {
        const unknown = config.checkSettings(arena, contents) catch &.{};
        if (unknown.len == 0) {
            printToStderr("diskview: {s} — every key is known\n", .{settings_path});
            return;
        }

        printToStderr("diskview: {s} — {d} unknown key(s), each is ignored:\n", .{ settings_path, unknown.len });
        for (unknown) |key| {
            printToStderr("  {s}\n", .{key});
        }
        std.process.exit(1);
    }

    var body: std.Io.Writer.Allocating = .init(arena);
    const out = &body.writer;

    try out.writeAll("home:        ");
    try out.writeAll(paths.home);
    try out.writeByte('\n');

    try out.writeAll("cache:       ");
    try out.writeAll(paths.cache_dir);
    try out.writeAll("  (snapshots)\n");

    try out.writeAll("config:      ");
    try out.writeAll(paths.config_dir);
    try out.writeAll("  (config.conf, policy.conf)\n");

    try out.writeAll("state:       ");
    try out.writeAll(paths.state_dir);
    try out.writeAll("  (history.jsonl, clean.lock)\n");

    const settings = config.Settings.load(arena, settings_path) catch config.Settings{};

    // The effective view: what the tool will do, each key with its
    // value, defaults included — the precedence is CLI > file > default,
    // and this prints the file-and-default half.
    try out.print("\n[scan]\n", .{});
    try out.print("  root:        {s}\n", .{settings.scan_root orelse "(command line, or the platform default)"});
    if (settings.scan_threads > 0) {
        try out.print("  threads:     {d}\n", .{settings.scan_threads});
    } else {
        try out.print("  threads:     (platform default)\n", .{});
    }
    if (settings.scan_skip.len > 0) {
        for (settings.scan_skip) |glob| {
            try out.print("  skip:        {s}\n", .{glob});
        }
    } else {
        try out.print("  skip:        (none — the scan reads everything on the mount)\n", .{});
    }
    if (settings.scan_max_depth > 0) {
        try out.print("  max-depth:   {d}\n", .{settings.scan_max_depth});
    }
    if (settings.scan_io_uring) {
        try out.print("  io-uring:    on\n", .{});
    }

    try out.print("\n[server]\n", .{});
    try out.print("  port:        {s}\n", .{if (settings.server_port > 0) "set (see [server] port)" else "8093"});
    if (settings.server_read_only) {
        try out.print("  read-only:   on\n", .{});
    }
    for (settings.server_allow_hosts) |host| {
        try out.print("  allow-host:  {s}\n", .{host});
    }

    try out.print("\n[clean]\n", .{});
    try out.print("  mode:        {s}\n", .{@tagName(settings.clean_mode)});
    try out.print("  min-age:     {d}d\n", .{settings.clean_min_age_seconds / 86400});
    try out.print("  max-fraction: {d}% of the tree per run (0 disables)\n", .{settings.clean_max_fraction});

    var any_tag_age = false;
    const tag_names = [_][]const u8{ "cache", "build", "logs", "deps", "trash", "models", "code", "docs", "media", "git", "other" };
    for (settings.tag_ages, 0..) |age, index| {
        if (age > 0) {
            try out.print("  [ages] {s}: {d}d\n", .{ tag_names[index], age / 86400 });
            any_tag_age = true;
        }
    }
    if (!any_tag_age) {
        try out.print("  [ages]       (none — the general min-age applies to every tag)\n", .{});
    }

    try out.print("\n[history]\n", .{});
    try out.print("  enabled:     {}\n", .{settings.history_enabled});
    try out.print("  rotation:    {d} MiB\n", .{settings.history_rotation_bytes / (1024 * 1024)});

    if (settings.security_safe_perms) {
        try out.print("\n[security]\n  require-safe-policy-perms: on\n", .{});
    }

    const policy_path = try paths.policy_file(arena);
    const loaded = config.Policy.load(arena, policy_path, paths.home) catch |err| switch (err) {
        error.OpenFailed => null,
        error.BadConfig => {
            try out.print("policy:      {s} — FAILED TO PARSE, clean refuses to run\n", .{policy_path});
            try writeAll(1, body.written());
            return;
        },
        else => return err,
    };

    if (loaded) |policy| {
        try out.print("policy:      {s} — {d} allow tags, {d} allow paths, {d} deny tags, {d} deny paths\n", .{
            policy_path,
            policy.allow_tags.len,
            policy.allow_paths.len,
            policy.deny_tags.len,
            policy.deny_paths.len,
        });
    } else {
        try out.print("policy:      {s} — none; the built-in default allows cache and build tags only\n", .{policy_path});
    }

    // The admin floor, when this machine has one: what no user rule can
    // reach, however the user's own file reads.
    if (floorPath(arena)) |floor| {
        const floor_loaded = config.Policy.loadFloor(arena, floor, paths.home) catch |err| switch (err) {
            error.OpenFailed => null,
            error.BadConfig => {
                try out.print("policy floor: {s} — INVALID, every removal command refuses to run\n", .{floor});
                try writeAll(1, body.written());
                return;
            },
            else => return err,
        };

        if (floor_loaded) |f| {
            try out.print("policy floor: {s} — {d} deny tags, {d} deny paths (denies no user rule can overrule)\n", .{
                floor,
                f.deny_tags.len,
                f.deny_paths.len,
            });
        }
    }

    try writeAll(1, body.written());
}

fn cmdPolicy(arena: std.mem.Allocator, init: std.process.Init.Minimal, args: []const [:0]const u8) !void {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "validate")) {
        exitWithError("usage: diskview policy validate [FILE]", .{});
    }

    const paths = try pathSetFor(arena, init);
    const file = if (args.len > 1) args[1] else try paths.policy_file(arena);

    const policy = config.Policy.load(arena, file, paths.home) catch |err| switch (err) {
        error.OpenFailed => {
            printToStderr("diskview: no policy file at {s}\n", .{file});
            std.process.exit(1);
        },
        error.BadConfig => {
            printToStderr("diskview: policy {s} is invalid; clean will refuse to run\n", .{file});
            std.process.exit(1);
        },
        else => return err,
    };

    var body: std.Io.Writer.Allocating = .init(arena);
    const out = &body.writer;

    try out.print("{s}: OK — {d} allow tags, {d} allow paths, {d} deny tags, {d} deny paths, mode {s}, min age {d}d\n", .{
        file,
        policy.allow_tags.len,
        policy.allow_paths.len,
        policy.deny_tags.len,
        policy.deny_paths.len,
        @tagName(policy.mode),
        policy.min_age_seconds / 86400,
    });

    try writeAll(1, body.written());
}

fn snapshotPath(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    root_path: []const u8,
) ![:0]const u8 {
    const hash = std.hash.Wyhash.hash(0, root_path);

    return std.fmt.allocPrintSentinel(
        allocator,
        "{s}/{x:0>16}.snapshot",
        .{ cache_dir, hash },
        0,
    );
}

/// `saveSnapshot` writes the tree to a temporary file and renames it over
/// the old snapshot, so a crash never leaves half a snapshot. Only the
/// coordinator calls it, between scans, so the tree doesn't change while it
/// is saved.
fn saveSnapshot(tree: *Tree) !void {
    try createParentFolders(tree.snapshot_path);

    // Two diskviews scanning the same root write the same snapshot; each
    // writes its own temporary file, and the last rename wins.
    var tmp_path_buffer: [platform.path_max]u8 = undefined;
    const tmp_path = try std.fmt.bufPrintSentinel(
        &tmp_path_buffer,
        "{s}.{d}.tmp",
        .{ tree.snapshot_path, platform.processId() },
        0,
    );

    // A file left there by an earlier process with this ID, or something
    // another user put there when the snapshot is under /tmp, is removed
    // rather than opened: `createFile` follows no link. Only its owner can
    // read it: a snapshot names the folders of everything the scan could
    // read.
    _ = platform.removeFile(tmp_path);

    const fd = try platform.createFile(tmp_path);
    defer platform.close(fd);
    errdefer _ = platform.removeFile(tmp_path);

    var buffer: [256 * 1024]u8 = undefined;
    var file_writer: FileWriter = .init(fd, &buffer);

    const writer = &file_writer.interface;

    try writer.writeAll(snapshot_magic);
    try writer.writeInt(i64, unixSeconds(), .little);
    try writeSnapshotNode(writer, tree.root.load(.acquire));
    try writer.flush();

    try platform.rename(tmp_path, tree.snapshot_path);
}

fn writeSnapshotNode(writer: *std.Io.Writer, node: *Node) std.Io.Writer.Error!void {
    try writer.writeInt(u8, @intFromEnum(node.kind.load(.monotonic)), .little);
    try writer.writeInt(u64, node.bytes.load(.monotonic), .little);
    try writer.writeInt(u64, node.apparent.load(.monotonic), .little);
    try writer.writeInt(u32, node.mtime.load(.monotonic), .little);
    try writer.writeInt(u64, node.files_count.load(.monotonic), .little);
    try writer.writeInt(u32, node.entries_count, .little);
    try writer.writeInt(u32, node.countChildren(), .little);
    try writer.writeInt(u32, node.name_size, .little);
    try writer.writeAll(node.name());

    // Folders carry their identity, for incremental rescans.
    if (node.kind.load(.monotonic) == .directory) {
        try writer.writeInt(u32, node.id_device, .little);
        try writer.writeInt(u32, node.id_inode, .little);
        try writer.writeInt(u32, node.own_mtime, .little);
        try writer.writeInt(u64, node.own_bytes, .little);
        try writer.writeInt(u64, node.own_apparent, .little);
    }

    var iterator = node.children();

    while (iterator.next()) |child| {
        try writeSnapshotNode(writer, child);
    }
}

/// `loadSnapshot` reads the snapshot into memory of its own and makes its
/// root the tree's.
fn loadSnapshot(tree: *Tree) !void {
    // A snapshot of a whole disk is tens of MB, which a mapping reads without
    // copying it to the heap first. The file must not shrink while it is
    // mapped; snapshots are only ever replaced by a rename.
    const contents = try platform.mapFile(tree.snapshot_path);
    defer platform.unmapFile(contents);

    var reader: std.Io.Reader = .fixed(contents);
    if (!std.mem.eql(u8, try reader.take(snapshot_magic.len), snapshot_magic)) {
        return error.SnapshotUnreadable;
    }

    const taken = try reader.takeInt(i64, .little);

    const memory = try createScanMemory(tree, 1);
    errdefer discardScanMemory(tree, memory);

    const root = try readSnapshotNode(&reader, memory, null, 0);
    memory.root = root;
    tree.root = .init(root);
    tree.snapshot_taken = taken;

    var status = tree.status.load(.monotonic).*;
    status.is_showing_snapshot = true;
    tree.publishStatus(status);
}

const ReadSnapshotError = std.Io.Reader.TakeEnumError ||
    std.mem.Allocator.Error ||
    error{SnapshotUnreadable};

/// `readSnapshotNode` reads a node at `depth` below the root, and its
/// children. The recursion goes as deep as the tree, which a path's length
/// limit keeps to a few thousand levels. A damaged snapshot that goes deeper,
/// or has a name longer than a path, is unreadable.
fn readSnapshotNode(
    reader: *std.Io.Reader,
    memory: *ScanMemory,
    parent: ?*Node,
    depth: usize,
) ReadSnapshotError!*Node {
    if (depth > platform.path_max) {
        return error.SnapshotUnreadable;
    }

    const kind = try reader.takeEnum(Kind, .little);
    const bytes = try reader.takeInt(u64, .little);
    const apparent = try reader.takeInt(u64, .little);
    const mtime = try reader.takeInt(u32, .little);
    const files_count = std.math.lossyCast(u32, try reader.takeInt(u64, .little));
    const entries_count = try reader.takeInt(u32, .little);
    const children_count = try reader.takeInt(u32, .little);
    const name_size = try reader.takeInt(u32, .little);
    if (name_size > platform.path_max) {
        return error.SnapshotUnreadable;
    }

    const name = try reader.take(name_size);

    // Snapshot nodes are what later scans compare with: each one's snapshot
    // size is its own.
    const node = try Node.create(&memory.arenas[0], .{
        .parent = parent,
        .bytes = .init(bytes),
        .apparent = .init(apparent),
        .mtime = .init(mtime),
        .files_count = .init(files_count),
        .snapshot_bytes = bytes,
        .entries_count = entries_count,
        .kind = .init(kind),
        .id_device = if (kind == .directory) try reader.takeInt(u32, .little) else 0,
        .id_inode = if (kind == .directory) try reader.takeInt(u32, .little) else 0,
        .own_mtime = if (kind == .directory) try reader.takeInt(u32, .little) else 0,
        .own_bytes = if (kind == .directory) try reader.takeInt(u64, .little) else 0,
        .own_apparent = if (kind == .directory) try reader.takeInt(u64, .little) else 0,
    }, name);

    if (parent) |folder| {
        folder.linkChild(node);
    }

    // The snapshot doesn't store how many unreadable folders a folder holds;
    // its children's counts add up to it.
    var unreadable_count: u32 = @intFromBool(kind == .unreadable);

    for (0..children_count) |_| {
        const child = try readSnapshotNode(reader, memory, node, depth + 1);
        unreadable_count +|= child.unreadable_count.load(.monotonic);
    }

    node.unreadable_count.store(unreadable_count, .monotonic);

    return node;
}

// ─── System ───────────────────────────────────────────────────────────────
//
// diskview calls the system directly rather than through `std.Io`; see
// `main`, and platform/ for the calls. These are what more than one part of
// diskview builds on them, or what stands in for one `std.Io` operation.

// ── Clocks ──

/// `monotonicMs` reads a clock that only moves forward, in milliseconds
/// from an unspecified start. Deadlines and durations use it.
fn monotonicMs() u64 {
    return platform.readClockNs(.monotonic) / std.time.ns_per_ms;
}

fn unixSeconds() i64 {
    return @intCast(platform.readClockNs(.realtime) / std.time.ns_per_s);
}

fn unixMicroseconds() u64 {
    return platform.readClockNs(.realtime) / std.time.ns_per_us;
}

// ── Files ──

/// `writeAll` writes all of `bytes` to `fd`.
fn writeAll(fd: i32, bytes: []const u8) std.Io.Writer.Error!void {
    var unwritten = bytes;

    while (unwritten.len > 0) {
        const written = platform.write(fd, unwritten) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WriteFailed => return error.WriteFailed,
        };

        unwritten = unwritten[written..];
    }
}

/// `FileWriter` writes to a file descriptor through a buffer.
const FileWriter = struct {
    fd: i32,
    interface: std.Io.Writer,

    fn init(fd: i32, buffer: []u8) FileWriter {
        return .{
            .fd = fd,
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        };
    }

    fn drain(
        writer: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const file_writer: *FileWriter = @alignCast(@fieldParentPtr("interface", writer));

        return drainTo(file_writer, writer, data, splat);
    }

    fn send(file_writer: *FileWriter, bytes: []const u8) std.Io.Writer.Error!void {
        return writeAll(file_writer.fd, bytes);
    }
};

/// `drainTo` is the `drain` of a writer whose `sink` can `send` a whole
/// slice: it sends the buffered bytes, then `data`, with its last slice
/// `splat` times, and returns how many bytes of `data` it sent.
fn drainTo(
    sink: anytype,
    writer: *std.Io.Writer,
    data: []const []const u8,
    splat: usize,
) std.Io.Writer.Error!usize {
    try sink.send(writer.buffered());
    writer.end = 0;

    var sent_size: usize = 0;

    for (data[0 .. data.len - 1]) |bytes| {
        try sink.send(bytes);

        sent_size += bytes.len;
    }

    for (0..splat) |_| {
        try sink.send(data[data.len - 1]);

        sent_size += data[data.len - 1].len;
    }

    return sent_size;
}

/// `createParentFolders` creates the folders above `path` that don't exist,
/// for their owner alone.
fn createParentFolders(path: []const u8) !void {
    var buffer: [platform.path_max]u8 = undefined;
    if (path.len >= buffer.len) {
        return error.NameTooLong;
    }

    @memcpy(buffer[0..path.len], path);

    // Every "/" after the first ends the path of a folder above; ending the
    // copy there for a moment names that folder.
    var start: usize = 1;

    while (std.mem.findScalarPos(u8, path, start, '/')) |slash| : (start = slash + 1) {
        buffer[slash] = 0;
        defer buffer[slash] = '/';

        try platform.createFolder(@ptrCast(&buffer));
    }
}
