---
title: Decompression
description: Decompressing data with brotli.zig.
---

# Decompression

## One-Shot

```zig
const out = try brotli.decompress(allocator, compressed);
defer allocator.free(out);
```

## Into a Preallocated Buffer

```zig
var dst: [1024]u8 = undefined;
const n = try brotli.decompressInto(allocator, compressed, &dst);
// dst[0..n] holds the decompressed bytes
```

## Streaming

```zig
var sd = brotli.StreamingDecompressor.init(allocator, .{});
defer sd.deinit();

var out_buf: [4096]u8 = undefined;
for (chunks) |chunk| {
    try sd.feed(chunk);
    while (true) {
        const n = try sd.take(&out_buf);
        if (n == 0) break;
        // consume out_buf[0..n]
    }
}
sd.endInput();
while (true) {
    const n = try sd.take(&out_buf);
    if (n == 0) break;
    // consume final out_buf[0..n]
}
```

## Raw Decoder

For exact control over input/output windows use `Decoder.decompressStream`
directly - see [Decoder](../api/decompressor).

## Errors

Malformed streams return specific errors such as `error.InvalidHeader`,
`error.InvalidMetaBlock`, `error.InvalidHuffmanTree`, `error.InvalidDistance`,
`error.InvalidDictionaryReference` or `error.CorruptStream`; truncated input
returns `error.TruncatedInput`, and configured limits return
`error.ResourceLimitExceeded` / `error.OutputLimitExceeded`. The underlying
decoder exposes precise `ErrorCode` values via `errorCode()`.
