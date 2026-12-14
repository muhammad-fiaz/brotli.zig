# Security Policy

## Supported Versions

| Version | Supported          |
|---------|--------------------|
| 0.0.8   | :white_check_mark: |
| 0.0.7   | :white_check_mark: |
| 0.0.6   | :white_check_mark: |
| 0.0.5   | :x:                |
| 0.0.4   | :x:                |
| < 0.0.4 | :x:                |

## Known issues in earlier releases

Releases before `0.0.8` could compute wrong matches (or trap with an integer
overflow in safety-checked builds) when compressing inputs larger than the
encoder's history window mask: the sliding buffer was rebased without
invalidating the persistent match-finder tables. `0.0.8` enforces a bounded
position space, re-indexes the hashers after every rebase, and adds a
multi-megabyte regression test. `0.0.8` also caps dictionary-sourced matches at
the dictionary end, so an encoder can no longer emit a compound reference that
a conforming decoder rejects, and tightens streaming-state handling
(feed-after-endInput, post-finish operations, writer error latching).

`0.0.8` additionally hardens dictionary and decoder handling: serialized shared
dictionaries are parsed with full bounds validation, context-map entries and
block-type/length symbols are validated before indexing, transform output is
clamped to its destination, and the raw dictionary limit now follows the
reference compound address space (`INT32_MAX`, 2 GiB - 1 byte, on every host)
instead of an artificial 16 MiB cap.

Releases before `0.0.6` did not build on 32-bit targets (`x86`, `armv7`, `thumb`,
`riscv32`). The quality 0 and quality 1 fast paths derived entropy-code symbol
indices from `std.math.log2_int(usize, ...)`, whose return type is
`Log2Int(usize)` - `u6` on a 64-bit host but only `u5` on a 32-bit host. Adding
a symbol-table base such as `nbits + 50` therefore compiled at 64 bits but
overflowed `u5` at 32 bits, either failing to compile or trapping with
`integer overflow` mid-compression. Callers targeting 32-bit platforms must
upgrade to `0.0.6` or later. `0.0.6` widens these intermediates to `usize`
explicitly and adds `x86-windows` / `x86-linux` to CI.

Releases before `0.0.5` could decode incorrectly when a compressed stream was
supplied in small pieces: the decoder did not always resume at the stage it
had stopped at, so literals, Huffman tables and distances could be read from
the wrong bit offset. Such input could yield corrupted output instead of an
error. `0.0.5` fixes this and adds regression coverage that decodes streams
from an independent implementation across every input and output chunk size.

Releases before `0.0.5` could also produce streams that a conforming decoder
rejects when the large-window extension is combined with a non-zero
`npostfix`. The encoder advertised a smaller distance alphabet than a decoder
derives from the stream header, which shifted the simple-tree symbol width and
desynchronised the bit stream. Callers that pass `largeWindow = true` together
with `nPostfix = 3` and a non-zero `nDirect` should upgrade to `0.0.5`.

Releases before `0.0.5` could abort while compressing highly repetitive input
larger than one metablock. The match finder capped a candidate match at the end
of the input buffer rather than the end of the current metablock, so a command
could describe bytes beyond its own block; serializing that block then read
past the end of the block slice and trapped with an out-of-bounds panic.
Reproduction: compress any input above the metablock size in which a single
match can span the boundary, for example a payload of the form
`"ABCD" * n` with `n` large enough to exceed the block size.

Applications that accept untrusted compressed data, or compress untrusted or
generated input, should upgrade to `0.0.8` or later.

## Reporting a Vulnerability

If you discover a security vulnerability in `brotli.zig`, please report it responsibly.

**Please do NOT open a public GitHub issue for security vulnerabilities.**

Instead:

1. Email **contact@muhammadfiaz.com** with details, or
2. Use [GitHub private vulnerability reporting](https://github.com/muhammad-fiaz/brotli.zig/security/advisories/new)

Include:
- A description of the vulnerability
- Steps to reproduce or a proof of concept
- The affected version(s)
- Any potential impact you have identified

You will receive an acknowledgement within **72 hours**. We aim to release a
fix within **30 days** depending on severity, and will publish a security
advisory once a patch is available.

## Scope

`brotli.zig` decompresses untrusted input by design. The following guarantees apply:

- Malformed, truncated, or hostile compressed data must never cause out-of-bounds
  reads/writes, undefined behavior, or hangs - only a returned `brotli.Error`
  (e.g., `error.CorruptStream`, `error.TruncatedInput`, `error.InvalidHeader`) or
  a failure code via `ErrorCode`.
- Decompression validates stream header window bits (including Large Window Brotli bounds),
  meta-block headers (nibbles, reserved bits, empty meta-blocks), Huffman tree constraints
  (simple and complex Huffman tables, code length sums, context map repeats), backward
  reference distances against the declared window and ring buffer limits, and dictionary
  word indices and transforms.
- Explicit resource limit options (`maxOutputSize` and `ringBufferSizeLimit`) protect
  against decompression amplification ("zip bomb") attacks.
- Allocation failures propagate cleanly as `error.OutOfMemory`.
- **Zero Hidden Global State**: There is no mutable global or static state anywhere in
  `brotli.zig`. Every function requires explicit allocator injection (`std.mem.Allocator`).
- **Thread Safety**: All one-shot functions and independent context instances
  (`Compressor`, `Decompressor`, `StreamingCompressor`, `StreamingDecompressor`) are
  fully thread-safe and can be executed concurrently across threads without synchronization.

Out of scope: misuse of the API (e.g., passing slices with invalid lifetimes) and attacks
on the Zig standard library or operating system itself.
