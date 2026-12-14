//! Error handling: every failure surfaces as a typed Zig error, and the
//! low-level decoder records a precise RFC 7932 `ErrorCode`.

const std = @import("std");
const brotli = @import("brotli");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Truncated garbage cannot form a valid window header.
    const garbage = [_]u8{ 0x91, 0xff, 0xff, 0xff };

    if (brotli.decompress(allocator, &garbage)) |output| {
        allocator.free(output);
        return error.UnexpectedSuccess;
    } else |e| {
        std.debug.print("one-shot failure: {s}\n", .{@errorName(e)});
    }

    // The low-level decoder keeps the exact diagnostic code and its
    // upstream-compatible name.
    var d = brotli.Decoder.init(allocator, .{});
    defer d.deinit();
    var in: []const u8 = &garbage;
    var out_buf: [64]u8 = undefined;
    var avail: []u8 = &out_buf;
    var total: u64 = 0;
    const r = d.decompressStream(&in, &avail, &total);
    std.debug.print("stream result: {s}; code: {s}\n", .{
        @tagName(r),
        d.errorCode().name(),
    });
}
