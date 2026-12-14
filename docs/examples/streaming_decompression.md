---
title: Streaming Decompression
description: Chunk-based decompression with StreamingDecompressor.
---

# Streaming Decompression

`examples/streaming_decompression.zig` - compresses a payload, then feeds the
compressed bytes in 5-byte chunks while draining through a deliberately tiny
7-byte output window.

## Client Code

```zig
//! Incremental decompression with StreamingDecompressor: the compressed
//! stream is fed in small chunks and output is drained through a deliberately
//! tiny output window as it appears.

const std = @import("std");
const brotli = @import("brotli");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const payload = comptime blk: {
        var s: []const u8 = "";
        for (0..8) |_| s = s ++ "The quick brown fox jumps over the lazy dog. ";
        break :blk s;
    };
    const compressed = try brotli.compressWithOptions(allocator, payload, .{ .quality = 9 });
    defer allocator.free(compressed);

    var sd = brotli.StreamingDecompressor.init(allocator, .{});
    defer sd.deinit();

    var out_buf: [7]u8 = undefined; // tiny output window forces many resumes
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    // Feed the stream in small slices to exercise chunked consumption.
    var i: usize = 0;
    while (i < compressed.len) : (i += 5) {
        const end = @min(i + 5, compressed.len);
        try sd.feed(compressed[i..end]);
        while (true) {
            const n = try sd.take(&out_buf);
            if (n == 0) break;
            try result.appendSlice(allocator, out_buf[0..n]);
        }
    }

    // No more input will arrive: drain the decoder and surface truncation.
    sd.endInput();
    while (!sd.isFinished()) {
        const n = try sd.take(&out_buf);
        if (n == 0) break;
        try result.appendSlice(allocator, out_buf[0..n]);
    }

    std.debug.print("streamed {d} -> {d} bytes; round trip {s}\n", .{
        compressed.len,
        result.items.len,
        if (std.mem.eql(u8, payload, result.items)) "OK" else "MISMATCH",
    });
}
```

## Output

```text
streamed 51 -> 360 bytes; round trip OK
```

Run it:

```bash
zig build run-streaming_decompression
```
