//! Reusing one Compressor and one Decompressor across independent streams:
//! `compress`/`decompress` reset per-stream state while keeping allocated
//! buffers, so no allocation churn occurs between payloads.

const std = @import("std");
const brotli = @import("brotli");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var encoder = brotli.Compressor.init(allocator, .{ .quality = 5 });
    defer encoder.deinit();
    var decoder = brotli.Decompressor.init(allocator, .{});
    defer decoder.deinit();

    const payloads = [_][]const u8{
        "Reusable contexts avoid allocation churn: initialize once, compress many streams. " ++
            "Reusable contexts avoid allocation churn: initialize once, compress many streams.",
        "The quick brown fox jumps over the lazy dog. The quick brown fox jumps over the lazy dog. " ++
            "The quick brown fox jumps over the lazy dog.",
        "Brotli window management keeps history in a bounded ring buffer; " ++
            "Brotli window management keeps history in a bounded ring buffer.",
    };

    for (payloads, 0..) |payload, i| {
        // Each call starts a fresh stream on the same context.
        const compressed = try encoder.compress(payload);
        defer allocator.free(compressed);
        const restored = try decoder.decompress(compressed);
        defer allocator.free(restored);

        std.debug.print("stream {d}: {d} -> {d} bytes; match {s}\n", .{
            i,
            payload.len,
            compressed.len,
            if (std.mem.eql(u8, payload, restored)) "OK" else "MISMATCH",
        });
    }
}
