//! Builds `diskview`, which embeds index.html, gzipped.
//!
//!     zig build                     a Debug build, for working on diskview
//!     zig build -Doptimize=<mode>   another mode, with debug information
//!     zig build release             the binary to ship: zig-out/bin/diskview
//!
//! The release build is ReleaseSafe, so Zig's safety checks stay on. A scan
//! spends most of its time in the kernel, which lists folders and reads each
//! entry's metadata, and a ReleaseFast build scans no faster; it would only
//! drop the checks. The release build is also stripped, which leaves out
//! stack traces, and main.zig then leaves out the fault handler too. It fails
//! when the binary grows past `release_size_max`.

const std = @import("std");

/// The release binary was 166 KiB (x86-64 Linux, Zig 0.16) when this limit
/// was set upstream. This fork's is 345 KiB on aarch64 Linux and 377 KiB
/// on x86-64 Linux with everything it adds: removal, classification,
/// configuration and policy, report, explain, the two-phase plan, the
/// admin floor, incremental rescans, the hash-chained history and the
/// metrics endpoint.
///
/// The limit had been raised three times without measuring — 256, 512,
/// 640, 768 — while the binary was 529/675 KiB, and one line accounted
/// for 142 KiB of that: a `std.debug.print` that pulled the whole of
/// `std.Io.Threaded` in. So: when the binary grows, run
/// `scripts/size-report.sh` and look before touching this number. Log
/// lines go through `printToStderr`; each `std.mem.sort` over a new
/// element type is 12 KB; each distinct thread entry function is 7 KB.
const release_size_max = 448 * 1024;

pub fn build(b: *std.Build) void {
    // `--release` would only pick a mode for the default build; the release
    // step builds the one profile that ships.
    if (b.release_mode != .off) {
        std.debug.print("diskview: --release is not supported; run `zig build release`.\n", .{});
        std.process.exit(2);
    }

    // The release binary is copied to other machines, so without -Dtarget or
    // -Dcpu it uses only the instructions every CPU of this architecture has.
    // The native CPU would let LLVM use this machine's extensions, such as
    // AVX2, and a server without them would stop at the first one.
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });

    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Set the optimization mode (default: Debug)",
    ) orelse .Debug;

    // ── The Page ──
    //
    // A tool built for this machine gzips index.html; main.zig embeds the
    // result as "index.html.gz".

    const compress_page = b.addExecutable(.{
        .name = "compress_page",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/compress_page.zig"),
            .target = b.graph.host,
        }),
    });

    const compress = b.addRunArtifact(compress_page);
    compress.addFileArg(b.path("index.html"));
    const page = compress.addOutputFileArg("index.html.gz");

    // ── Default Build ──

    b.installArtifact(addDiskview(b, page, .{ .target = target, .optimize = optimize }));

    // ── Tests ──
    //
    // The removal tests move and delete real files, so `make test` runs
    // this step inside a container, with a scratch root of its own; on a
    // host the tests skip themselves unless told otherwise. See Makefile
    // and the bottom of removal.zig.

    const test_module = b.createModule(.{
        .root_source_file = b.path("tests.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The removal tests read DISKVIEW_TEST_* through the libc environ;
    // the product binary stays libc-free.
    test_module.link_libc = true;
    test_module.addAnonymousImport("index.html.gz", .{ .root_source_file = page });

    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);
    run_tests.has_side_effects = true;

    const test_step = b.step("test", "Run the tests (deletion tests need a scratch root)");
    test_step.dependOn(&run_tests.step);

    // ── Release Build ──
    //
    // A stripped build has no stack traces to read unwind tables, so they
    // are left out too, as ziglint's release build does.

    const release_binary = addDiskview(b, page, .{
        .target = target,
        .optimize = .ReleaseSafe,
        .use_llvm = true,
        .strip = true,
        .unwind_tables = .none,
    });

    const install_release = b.addInstallArtifact(release_binary, .{});
    install_release.step.dependOn(&SizeCheck.create(b, release_binary.getEmittedBin()).step);

    const release = b.step("release", "Build the stripped ReleaseSafe binary to ship");

    if (b.user_input_options.contains("optimize")) {
        const fixed_profile = b.addFail(
            "release has a fixed profile; it does not accept -Doptimize",
        );
        release.dependOn(&fixed_profile.step);
    } else {
        release.dependOn(&install_release.step);
    }
}

const DiskviewOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    use_llvm: ?bool = null,
    strip: ?bool = null,
    unwind_tables: ?std.builtin.UnwindTables = null,
};

fn addDiskview(
    b: *std.Build,
    page: std.Build.LazyPath,
    options: DiskviewOptions,
) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .strip = options.strip,
        .unwind_tables = options.unwind_tables,
    });

    module.addAnonymousImport("index.html.gz", .{ .root_source_file = page });

    const exe = b.addExecutable(.{
        .name = "diskview",
        .root_module = module,
        .use_llvm = options.use_llvm,
    });

    // The Windows build links the DLLs its platform file declares: the
    // sockets, the console handler and the randomness come from outside
    // kernel32's always-linked surface.
    if (options.target.result.os.tag == .windows) {
        exe.root_module.linkSystemLibrary("ws2_32", .{});
        exe.root_module.linkSystemLibrary("advapi32", .{});
        exe.root_module.linkSystemLibrary("shell32", .{});
    }

    return exe;
}

/// `SizeCheck` fails the release build when the binary is larger than
/// `release_size_max`, and otherwise prints its size.
const SizeCheck = struct {
    step: std.Build.Step,
    binary: std.Build.LazyPath,

    fn create(b: *std.Build, binary: std.Build.LazyPath) *SizeCheck {
        const check = b.allocator.create(SizeCheck) catch {
            @panic("OOM");
        };

        check.* = .{
            .step = .init(.{
                .id = .custom,
                .name = "check the release binary's size",
                .owner = b,
                .makeFn = make,
            }),
            .binary = binary.dupe(b),
        };

        binary.addStepDependencies(&check.step);

        return check;
    }

    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) !void {
        _ = options;

        const check: *SizeCheck = @fieldParentPtr("step", step);
        const b = step.owner;
        const path = check.binary.getPath2(b, step);

        const stat = std.Io.Dir.cwd().statFile(b.graph.io, path, .{}) catch |err| {
            return step.fail("can't read the size of {s}: {t}", .{ path, err });
        };

        const size_kib = @as(f64, @floatFromInt(stat.size)) / 1024;
        const size_max_kib = release_size_max / 1024;

        if (stat.size > release_size_max) {
            return step.fail("diskview release binary: {d:.1} KiB, over the {d} KiB limit", .{
                size_kib,
                size_max_kib,
            });
        }

        std.debug.print("diskview release binary: {d:.1} KiB of {d} KiB allowed\n", .{
            size_kib,
            size_max_kib,
        });
    }
};
