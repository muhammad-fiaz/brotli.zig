---
title: Dictionaries
description: Shared custom dictionaries for small-payload compression.
---

# Dictionaries

Attach identical raw dictionary bytes to encoder and decoder:

## Encoder

```zig
var enc = brotli.Encoder.init(allocator, .{});
defer enc.deinit();
if (!enc.attachDictionary(dict_bytes)) return error.InvalidDictionary;
// must precede first compressStream
```

## Decoder

```zig
var d = brotli.Decoder.init(allocator, .{});
defer d.deinit();
if (!d.attachDictionary(dict_bytes)) return error.InvalidDictionary;
// must precede first input byte
```

## Shared and Compound Dictionaries

For multi-chunk or compound dictionaries, use `brotli.SharedDictionary`:

```zig
var dict = brotli.SharedDictionary.init(allocator);
defer dict.deinit();

_ = dict.attach(.raw, prefix_chunk_1);
_ = dict.attach(.raw, prefix_chunk_2);

const compressed = try brotli.compressWithSharedDictionary(allocator, payload, &dict, .{ .quality = 9 });
defer allocator.free(compressed);

const original = try brotli.decompressWithSharedDictionary(allocator, compressed, &dict, .{});
defer allocator.free(original);
```

## Notes

- The decoder references dictionary data - keep it alive. The encoder copies it into its history buffer on attach.
- The encoder can match attached prefix bytes only while they remain in its window-sized history. Streams much larger than the window may compress less than the reference, which keeps a separate prepared-dictionary index; decoding is unaffected.
- Max size: `MAX_RAW_DICT_SIZE` (`INT32_MAX`, 2 GiB - 1 byte, on every host); the encoder is additionally bounded by its 31-bit position space and available memory.
- Supports up to 15 compound chunks with `brotli.SharedDictionary`.
- Serialized shared dictionaries are supported: attach with `dict.attach(.serialized, payload)` to use LZ77 prefix chunks, custom word lists, custom transforms and context-based dictionary selection.
- Custom transforms whose output is more than 64 bytes longer (or 63 bytes shorter) than the base word cannot be encoded as a single dictionary copy: the command format stores that difference in a signed 7-bit field. The decoder still accepts such transforms from other encoders; our encoder skips them as dictionary references and compresses those bytes with ordinary LZ77 and literals instead.
- Streams produced with a dictionary cannot be decoded without the identical dictionary.
- Attached dictionaries survive `reset(null)` on reused contexts.
- The RFC 7932 static dictionary is built in on both sides automatically.

Full walkthrough: [Dictionary Compression](../examples/dictionary_compression).