---
title: Dictionaries
description: Built-in RFC 7932 static dictionary and custom shared dictionary support in brotli.zig.
---

# Dictionaries

Brotli utilizes two distinct dictionary mechanisms to dramatically improve compression ratios, particularly on small messages and structured documents:

1. **RFC 7932 Built-In Static Dictionary**: Embedded directly into the library (122,784 bytes of common English, HTML, XML, and punctuation fragments). Always available out of the box with zero runtime setup or transmission overhead.
2. **Custom Raw Dictionaries**: User-supplied shared corpora attached to both the encoder and decoder as LZ77 prefix history.
3. **Serialized Shared Dictionaries**: Payloads carrying prefix chunks plus optional custom word lists, transform lists, and a literal-context map that selects between them.

## Using Custom Dictionaries via Options

The simplest method is passing `customDictionary` in options:

### Compression

```zig
const brotli = @import("brotli");

const dict = "{\"status\":200,\"message\":\"ok\",\"data\":[";
const json_payload = "{\"status\":200,\"message\":\"ok\",\"data\":[{\"id\":1}]}";

const compressed = try brotli.compressWithOptions(allocator, json_payload, .{
    .quality = 11,
    .customDictionary = dict,
});
defer allocator.free(compressed);
```

### Decompression

```zig
const decompressed = try brotli.decompressWithOptions(allocator, compressed, .{
    .customDictionary = dict,
});
defer allocator.free(decompressed);

try std.testing.expectEqualStrings(json_payload, decompressed);
```

## Attaching Dictionaries to Contexts

You can also attach a dictionary dynamically to `Compressor`, `Decompressor`, or `StreamingCompressor`:

### `Compressor.attachDictionary`

```zig
var comp = brotli.Compressor.init(allocator, .{ .quality = 9 });
defer comp.deinit();

if (!comp.attachDictionary(shared_corpus)) {
    return error.InvalidDictionary;
}

// Compress data referencing shared_corpus...
```

### `Decompressor.attachDictionary`

```zig
var dec = brotli.Decompressor.init(allocator, .{});
defer dec.deinit();

if (!dec.attachDictionary(shared_corpus)) {
    return error.InvalidDictionary;
}

// Decompress streams produced with shared_corpus...
```

## Shared and Compound Dictionaries (`brotli.SharedDictionary`)

For multi-chunk compound dictionary scenarios, `brotli.SharedDictionary` manages up to 15 chunks (`MAX_COMPOUND_DICTS = 15`) and up to `MAX_RAW_DICT_SIZE` total size (`INT32_MAX`, i.e. 2 GiB - 1 byte, on every host, matching the reference's signed 32-bit compound addressing):

```zig
const brotli = @import("brotli");

var dict = brotli.SharedDictionary.init(allocator);
defer dict.deinit();

_ = dict.attach(.raw, "prefix_chunk_one");
_ = dict.attach(.raw, "prefix_chunk_two");

// One-shot helpers
const compressed = try brotli.compressWithSharedDictionary(allocator, payload, &dict, .{ .quality = 9 });
defer allocator.free(compressed);

const decompressed = try brotli.decompressWithSharedDictionary(allocator, compressed, &dict, .{});
defer allocator.free(decompressed);
```

### Streaming with Shared Dictionaries

Attach `SharedDictionary` instances directly to streaming codecs:

```zig
// Streaming compressor
var sc = brotli.StreamingCompressor.init(allocator, .{ .quality = 7 });
defer sc.deinit();
_ = sc.attachSharedDictionary(&dict);

// Streaming decompressor
var sd = brotli.StreamingDecompressor.init(allocator, .{});
defer sd.deinit();
_ = sd.attachSharedDictionary(&dict);
```

## Rules and Operational Constraints

- **Exact Match Required**: The decoder must receive the byte-for-byte identical dictionary that was attached during compression.
- **Memory Semantics**: The decoder references dictionary memory (the slice must outlive decoding). The encoder copies attached bytes into its history buffer at attach time.
- **Window-Limited Prefix Matching**: The encoder keeps attached prefix bytes in its sliding history. Once the stream has advanced past the configured window, compaction drops those bytes, so later positions cannot reference the original prefix. Streams much larger than the window can therefore compress less than the reference, which maintains a separate prepared-dictionary index. This is a ratio-only difference; output remains fully decodable.
- **Call Order**: When using context objects, `attachDictionary()` or `attachSharedDictionary()` must be called **before** any input data is fed. `reset(null)` keeps attached dictionaries; `reset(options)` replaces them with the ones named in `options`.
- **Maximum Size**: `MAX_RAW_DICT_SIZE` is `INT32_MAX` (2 GiB - 1 byte) on every host, matching the reference's signed 32-bit compound address space. The encoder additionally keeps its buffer positions inside a 31-bit space, so the practical dictionary bound is roughly 2 GiB minus the emit reserve and the caller's available memory.
- **Dictionary Types**: Raw prefix dictionaries (`.raw`) and serialized dictionaries (`.serialized`) are both accepted.

## Serialized Shared Dictionaries

`SharedDictionary.attach(.serialized, payload)` parses the serialized format used by the Brotli reference implementation (upstream marks it experimental). A payload may contain:

- one LZ77 prefix chunk (like a raw dictionary),
- up to 64 custom word lists (word lengths 4..31),
- up to 64 custom transform lists (arbitrary prefix/suffix strings and all 23 transform types, including SHIFT with parameters),
- a mapping from up to 64 dictionaries to (word list, transform list) pairs,
- an optional 64-entry literal context map selecting the dictionary per context.

The decoder applies custom words and transforms exactly like the reference, including its multi-dictionary fallback. The encoder indexes the configured word/transform lists so compressed streams can reference them.

The command format records the difference between a dictionary word's base length and the transformed output length in a signed 7-bit field. The encoder therefore emits a custom dictionary reference only when that difference is within `-64..+63` bytes; a transform that expands or shrinks a word further is still accepted and decoded, but the encoder represents those bytes with normal LZ77 matches and literals instead of one dictionary copy. This affects compression ratio only, never the decoded output.

```zig
var dict = brotli.SharedDictionary.init(allocator);
defer dict.deinit();
if (!dict.attach(.serialized, payload)) return error.InvalidDictionary;

const compressed = try brotli.compressWithSharedDictionary(
    allocator, data, &dict, .{ .quality = 11 },
);
defer allocator.free(compressed);
const restored = try brotli.decompressWithSharedDictionary(
    allocator, compressed, &dict, .{},
);
defer allocator.free(restored);
```

Both sides must use byte-identical payloads. At most one custom static dictionary (word/transform lists) can be attached per codec instance; prefix chunks from further dictionaries may still be appended. The serialized payload is referenced, not copied, and must outlive the dictionary; the parsed instance arrays are owned by the `SharedDictionary` and freed by `deinit`.

## Built-In Static Dictionary (`brotli.Dictionary`)

The RFC 7932 static dictionary is implemented in `src/dictionary/dictionary.zig` and re-exported as `brotli.Dictionary`:

```zig
pub const data: []const u8           // 122,784 bytes of raw static dictionary
pub const size: usize = 122784;
```

It requires no explicit setup; any standard Brotli stream referencing words or transforms in the static dictionary resolves them automatically.
