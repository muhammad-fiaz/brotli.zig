---
title: Error Handling
description: Corruption, truncation, and detailed decoder diagnostics.
---

# Error Handling

`examples/error_handling.zig` - every failure surfaces as a typed Zig error,
and the low-level decoder records a precise `ErrorCode`.

## Client Code

```zig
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
```

## Output

```text
one-shot failure: InvalidHeader
stream result: err; code: ERROR_FORMAT_WINDOW_BITS
```

## Detailed Decoder Diagnostics

The decoder never panics on untrusted input. Any format violation returns
`.err` with a named code mirroring the upstream `BrotliDecoderErrorCode`
values:

```zig
var d = brotli.Decoder.init(allocator, .{});
defer d.deinit();

const r = d.decompressStream(&in, &avail, &total);
if (r == .err) {
    std.debug.print("failed: {s}\n", .{d.errorCode().name()});
    // e.g. "ERROR_FORMAT_WINDOW_BITS", "ERROR_FORMAT_PADDING_1", ...
}
```

## Error Categories

| Error | Cause |
|-------|-------|
| `error.InvalidHeader` | Malformed window bits, nibbles, or padding |
| `error.InvalidMetaBlock` | Reserved bits or unparseable meta-block header |
| `error.InvalidHuffmanTree` | Inconsistent Huffman code lengths / context map |
| `error.InvalidDistance` | Backward reference outside the window/address space |
| `error.InvalidDictionaryReference` | Bad static/compound dictionary address or transform |
| `error.CorruptStream` | Generic structural corruption |
| `error.TruncatedInput` | Stream ended mid-decode |
| `error.ResourceLimitExceeded` | `ringBufferSizeLimit`, or `decompressInto` target too small |
| `error.OutputLimitExceeded` | `maxOutputSize` exceeded in the one-shot helpers |
| `error.InvalidStreamingState` | Misuse, e.g. feeding after `endInput` |
| `error.BrotliCompressionFailed` | Encoder failure |
| `error.OutOfMemory` | Propagated from any allocation |

Run it:

```bash
zig build run-error_handling
```
