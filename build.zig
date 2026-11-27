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

/// The release binary was 166 KiB (x86-64 Linux, Zig 0.16) when this limit was set.
const release_size_max = 256 * 1024;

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

    return b.addExecutable(.{
        .name = "diskview",
        .root_module = module,
        .use_llvm = options.use_llvm,
    });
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
