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
