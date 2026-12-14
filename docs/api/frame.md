---
title: Format Introspection & Bitstream
description: Stream structure, bounds calculation, BitReader/bit_writer, and format introspection in brotli.zig.
---

# Format Introspection & Bitstream

Unlike archive container formats (such as ZIP or TAR), standard Brotli streams (RFC 7932) do not feature an uncompressed length header or magic numbers. The stream consists of:

1. **Stream Header**: 1 to 4 bits specifying the sliding window size (`WBITS`), plus the optional Large Window extension header.
2. **Sequence of Meta-Blocks**: Each meta-block is preceded by a variable-length header specifying uncompressed length (`MLEN`), compression mode (uncompressed, empty, or Huffman compressed), and block tree structures.
3. **Stream Terminator**: An empty meta-block marked with `ISLAST = 1` and `ISLASTEMPTY = 1`.

## Size Bounds & Verification

### `maxCompressedSize`

```zig
pub fn maxCompressedSize(input_size: usize) usize
```

Calculates an upper bound on the memory required to hold the compressed bitstream for an input of `input_size` bytes (mirroring `BrotliEncoderMaxCompressedSize`). Even if the data is completely incompressible, the compressed output fits within this bound. The result saturates at `std.math.maxInt(usize)` rather than wrapping.

### Buffer Validation with `decompressInto`

```zig
pub fn decompressInto(
    allocator: std.mem.Allocator,
    input: []const u8,
    output: []u8,
) !usize
```

Decompresses directly into a fixed slice without dynamic heap reallocation for output data. If the stream attempts to write beyond `output.len`, decompression fails with `error.ResourceLimitExceeded`.

```zig
var buffer: [65536]u8 = undefined;
const bytes_written = try brotli.decompressInto(allocator, compressed_slice, &buffer);
const original_data = buffer[0..bytes_written];
```

## Low-Level Bitstream Utilities

For advanced applications requiring direct access to the Brotli bit-level protocol, `brotli.zig` re-exports the `BitReader` and `bit_writer` primitives:

### `BitReader` (`brotli.BitReader`)

Defined in `src/bitstream/bit_reader.zig`. It is an LSB-first 64-bit accumulator:

```zig
pub const BitReader = struct {
    val: u64,          // pre-fetched bits; only low bit_pos bits are valid
    bit_pos: u32,      // number of valid bits (0..64)
    input: []const u8, // current input window
    pos: usize,        // byte offset of the next unread byte

    pub fn init(input: []const u8) BitReader
    pub fn setInput(br: *BitReader, input: []const u8) void
    pub fn reset(br: *BitReader, input: []const u8) void
    pub fn availIn(br: *const BitReader) usize
    pub fn availableBits(br: *const BitReader) u32
    pub fn ensureBits(br: *BitReader, n_bits: u32) bool
    pub fn getBits(br: *const BitReader, n_bits: u6) u64
    pub fn dropBits(br: *BitReader, n_bits: u32) void
    pub fn readBits24(br: *BitReader, n_bits: u32) ?u64
    pub fn readBits32(br: *BitReader, n_bits: u32) ?u64
    pub fn safeReadBits(br: *BitReader, n_bits: u32, val: *u64) bool
    pub fn jumpToByteBoundary(br: *BitReader) bool
    pub fn unload(br: *BitReader) void
};
```

### `bit_writer` (`brotli.bit_writer`)

Defined in `src/bitstream/bit_writer.zig`:

```zig
pub fn writeBits(n_bits: u6, bits: u64, pos: *usize, array: []u8) void
pub fn writeBitsPrepareStorage(pos: usize, array: []u8) void
pub fn jumpToByteBoundary(pos: *usize, storage: []u8) void
```

## Format Introspection Example

`examples/format_introspection.zig` prints the library and spec versions, quality
and window ranges, and alphabet limits. Library metadata is available directly:

```zig
const brotli = @import("brotli");

std.debug.print("library : {s} ({d})\n", .{
    brotli.versionString(), brotli.versionNumber(),
});
std.debug.print("spec    : {s}\n", .{brotli.specVersion});
std.debug.print("quality : {d}..{d} (default {d})\n", .{
    brotli.MIN_QUALITY, brotli.MAX_QUALITY, brotli.DEFAULT_QUALITY,
});
std.debug.print("window  : {d}..{d} (large: {d})\n", .{
    brotli.MIN_WINDOW_BITS, brotli.MAX_WINDOW_BITS, brotli.LARGE_MAX_WINDOW_BITS,
});
```

Peeking at the first header bits of a stream with `BitReader`:

```zig
var br = brotli.BitReader.init(stream_data);
const first = br.readBits24(1).?; // WBITS first bit
if (first == 0) {
    // 16-bit window
} else {
    const three = br.readBits24(3).?;
    if (three != 0) {
        // window bits = 17 + three
    } else {
        const sub = br.readBits24(3).?;
        // sub == 1 -> large-window marker followed by 6 window bits
        // otherwise window bits = 8 + sub (17 when sub == 0)
    }
}
```

Run it with `zig build run-format_introspection`.
