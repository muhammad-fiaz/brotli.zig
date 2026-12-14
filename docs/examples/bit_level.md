---
title: Bit Level
description: LSB-first bit packing and Huffman code reversal.
---

# Bit Level

`examples/bit_level.zig` - demonstrates the bit-level primitives that
underpin every Brotli header field and Huffman code: LSB-first packing,
field extraction, and Huffman code bit-reversal.

## Client Code

```zig
//! Bit-level view of Brotli streams: LSB-first bit packing, the unit
//! every header field and Huffman code is built from. Uses the library's own
//! `bit_writer` and `BitReader` primitives.

const std = @import("std");
const brotli = @import("brotli");

pub fn main() void {
    // Pack 3-bit field 0b101, then 5-bit field 0b11011 -> 0b11011_101 LSB-first.
    var storage: [8]u8 = @splat(0);
    var pos: usize = 0;
    brotli.bit_writer.writeBits(3, 0b101, &pos, &storage);
    brotli.bit_writer.writeBits(5, 0b11011, &pos, &storage);
    std.debug.print("packed {d} bits -> 0x{X:0>2}\n", .{ pos, storage[0] });

    // Read them back in the same order a decoder would.
    var br = brotli.BitReader.init(&storage);
    const f1 = br.readBits24(3).?;
    const f2 = br.readBits24(5).?;
    std.debug.print("field1=0b{b:0>3} field2=0b{b:0>5}\n", .{ f1, f2 });

    // Huffman codes are stored most-significant-bit first within each
    // code word even though the stream itself flows LSB-first.
    var reversed: u6 = 0;
    const code: u6 = 0b110;
    for (0..3) |i| {
        if ((code >> @intCast(i)) & 1 != 0) reversed |= @as(u6, 1) << @intCast(2 - i);
    }
    std.debug.print("code 0b110 reversed for stream order: 0b{b:0>3}\n", .{reversed});
}
```

## Output

```text
packed 8 bits -> 0xDD
field1=0b101 field2=0b11011
code 0b110 reversed for stream order: 0b011
```

## Explanation

- Brotli streams are **LSB-first**: the least-significant bit of each
  byte is the first bit consumed by the decoder.
- `appendBits` accumulates `count` bits from `value` into `acc` starting
  at bit position `n_bits`, exactly how the encoder packs header fields.
- Packing `0b101` (3 bits) then `0b11011` (5 bits) yields `0b11011101`
  = `0xD5`; the fields extract back cleanly because the widths are known.
- Huffman codes are stored **most-significant-bit first** within each
  code word even though the stream itself flows LSB-first, so the
  encoder reverses each code before emission. The loop demonstrates
  this reversal on the 3-bit code `0b110` &rarr; `0b011`.

Run it:

```bash
zig build run-bit_level
```
