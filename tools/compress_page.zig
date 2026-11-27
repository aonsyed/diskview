//! Gzips the page for build.zig, which embeds the result in diskview:
//!
//!     compress_page <index.html> <index.html.gz>
//!
//! diskview sends the page with `content-encoding: gzip`, so the executable
//! carries about a quarter of the page's size, and the page loads faster
//! over a tunnel. This runs on the build machine only.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len != 3) {
        std.debug.print("usage: compress_page <input> <output>\n", .{});
        std.process.exit(2);
    }

    const page = try std.Io.Dir.cwd().readFileAlloc(io, args[1], init.gpa, .unlimited);
    defer init.gpa.free(page);

    const output_file = try std.Io.Dir.cwd().createFile(io, args[2], .{});
    defer output_file.close(io);

    var output_buffer: [64 * 1024]u8 = undefined;
    var output = output_file.writer(io, &output_buffer);

    // The best compression costs nothing noticeable for one small page.
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compress: std.compress.flate.Compress = try .init(
        &output.interface,
        &window,
        .gzip,
        .best,
    );

    try compress.writer.writeAll(page);
    try compress.finish();
    try output.interface.flush();
}
