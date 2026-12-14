---
title: Streaming
description: Chunked compression and decompression.
---

# Streaming

## Compress

```zig
var sc = brotli.StreamingCompressor.init(allocator, .{ .quality = 9 });
defer sc.deinit();

for (chunks) |chunk| {
    const piece = try sc.process(chunk);
    defer allocator.free(piece);
    // append piece to output sink
}
const tail = try sc.finishAlloc();
defer allocator.free(tail);
// flush semantics: call sc.flushAlloc() to force blocks without ending the stream
```

The writer-based variants (`write`, `flush`, `finish`) take a `*std.Io.Writer`
and produce the same bytes without allocating result slices.

## Decompress

```zig
var sd = brotli.StreamingDecompressor.init(allocator, .{});
defer sd.deinit();

var buf: [4096]u8 = undefined;
for (chunks) |chunk| {
    try sd.feed(chunk);
    while (true) {
        const n = try sd.take(&buf);
        if (n == 0) break;
        // consume buf[0..n]
    }
}
```

## Progress

```zig
sc.setProgress(myCallback, &my_ctx);
```

Fires during large streaming compressions - wire it to a progress bar.

## End of Input

```zig
sd.endInput();
```

Signals that no more compressed data will arrive. Call it after feeding the
last chunk, then keep calling `take` until it returns zero. If the stream was
truncated, `take` fails with `error.TruncatedInput` instead of stalling.
Feeding more data after `endInput` returns `error.InvalidStreamingState`.
