//! Encoder-side match index over custom shared-dictionary word and transform
//! lists. The built-in dictionary keeps its fast precomputed LUT; everything
//! else is indexed here by the first four bytes of each transformed word.

const std = @import("std");
const dset = @import("../common/dictionary_set.zig");
const static_dict = @import("static_dict.zig");

pub const Candidate = struct {
    /// Transformed output length (bytes produced by the reference).
    len: usize,
    /// Base word length carried in the copy-length field.
    len_code: usize,
    word_idx: u16,
    transform_idx: u8,
    dict_id: u8,
};

const HASH_BITS = 15;
const NUM_BUCKETS: usize = @as(usize, 1) << HASH_BITS;

fn hash4(data: []const u8) u32 {
    const v = std.mem.readInt(u32, data[0..4], .little);
    return (v *% 0x1E35A7BD) >> @intCast(32 - HASH_BITS);
}

const Entry = struct {
    len: u8,
    transform_idx: u8,
    word_idx: u16,
    dict_id: u8,
    next: u32,
};

pub const Index = struct {
    allocator: std.mem.Allocator,
    heads: []u32,
    entries: []Entry,
    /// Allocated entry capacity (entries above it are unused).
    entries_cap: usize,

    pub fn deinit(self: *Index) void {
        self.allocator.free(self.heads);
        self.allocator.free(self.entries.ptr[0..self.entries_cap]);
        self.* = undefined;
    }

    /// Indexes every transform of every word of every dictionary in the set,
    /// except the fully built-in (RFC words + RFC transforms) pair, which the
    /// fast LUT already covers.
    pub fn build(allocator: std.mem.Allocator, set: *const dset.Set) !Index {
        var total_u64: u64 = 0;
        var dict_id: usize = 0;
        while (dict_id < set.num_dictionaries) : (dict_id += 1) {
            const words = set.wordFor(dict_id);
            const tr = set.transformFor(dict_id);
            if (words == &dset.builtin_dictionary and tr == &dset.builtin_transform) continue;
            var len: usize = dset.MIN_WORD_LENGTH;
            while (len <= dset.MAX_WORD_LENGTH) : (len += 1) {
                total_u64 += @as(u64, words.numWords(len)) * tr.num_transforms;
            }
        }
        if (total_u64 >= std.math.maxInt(u32)) return error.OutOfMemory;
        const total: usize = @intCast(total_u64);

        const heads = try allocator.alloc(u32, NUM_BUCKETS);
        errdefer allocator.free(heads);
        @memset(heads, 0);
        const entries = try allocator.alloc(Entry, total);
        errdefer allocator.free(entries);

        var scratch: [600]u8 = undefined;
        var at: usize = 0;
        dict_id = 0;
        while (dict_id < set.num_dictionaries) : (dict_id += 1) {
            const words = set.wordFor(dict_id);
            const tr = set.transformFor(dict_id);
            if (words == &dset.builtin_dictionary and tr == &dset.builtin_transform) continue;
            var len: usize = dset.MIN_WORD_LENGTH;
            while (len <= dset.MAX_WORD_LENGTH) : (len += 1) {
                const num_words = words.numWords(len);
                var wi: u32 = 0;
                while (wi < num_words) : (wi += 1) {
                    const word = words.data[words.offsets_by_length[len] + wi * len ..][0..len];
                    var ti: u32 = 0;
                    while (ti < tr.num_transforms) : (ti += 1) {
                        const n = tr.apply(&scratch, word, ti);
                        if (n < 4) continue;
                        const key = hash4(scratch[0..n]);
                        entries[at] = .{
                            .len = @intCast(len),
                            .transform_idx = @intCast(ti),
                            .word_idx = @intCast(wi),
                            .dict_id = @intCast(dict_id),
                            .next = heads[key],
                        };
                        heads[key] = @intCast(at + 1);
                        at += 1;
                    }
                }
            }
        }
        return .{
            .allocator = allocator,
            .heads = heads,
            .entries = entries[0..at],
            .entries_cap = total,
        };
    }

    pub const Found = struct {
        candidate: Candidate,
        /// Length of the transformed output that matched.
        match_len: usize,
        /// Stream distance the decoder must see for this reference.
        distance: usize,
    };

    /// Finds the best transformed-word match at `data` for the dictionary
    /// selected by the literal context. `base` is the distance base
    /// (`min(stream_pos, window) + attached dictionary size`).
    pub fn find(
        self: *const Index,
        set: *const dset.Set,
        builtin_lut: ?*const static_dict.Lut,
        data: []const u8,
        p1: u8,
        p2: u8,
        context_lut: []const u8,
        min_len: usize,
        max_len: usize,
        base: usize,
        max_distance: usize,
    ) ?Index.Found {
        if (data.len < 4) return null;
        const dict_id: usize = if (set.context_based)
            set.context_map[@as(usize, context_lut[p1]) | @as(usize, context_lut[256 + @as(usize, p2)])]
        else
            0;

        {
            const words = set.wordFor(dict_id);
            const tr = set.transformFor(dict_id);
            if (words == &dset.builtin_dictionary and tr == &dset.builtin_transform) {
                const lut = builtin_lut orelse return null;
                const c = static_dict.findBest(lut, data, min_len, max_len) orelse return null;
                return .{
                    .candidate = .{
                        .len = c.len,
                        .len_code = c.len_code,
                        .word_idx = c.word_idx,
                        .transform_idx = @intCast(c.transform_idx),
                        .dict_id = @intCast(dict_id),
                    },
                    .match_len = c.len,
                    .distance = base + 1 + ((@as(usize, c.transform_idx) << @intCast(set.wordFor(dict_id).size_bits_by_length[c.len_code])) | c.word_idx),
                };
            }
        }

        const key = hash4(data);
        var cur = self.heads[key];
        var best: ?Found = null;
        var scratch: [600]u8 = undefined;
        while (cur != 0) {
            const e = self.entries[cur - 1];
            cur = e.next;
            if (e.dict_id != dict_id) continue;
            const words = set.wordFor(dict_id);
            const tr = set.transformFor(dict_id);
            const shift: u5 = @intCast(words.size_bits_by_length[e.len]);
            const address: usize = (@as(usize, e.transform_idx) << shift) | e.word_idx;
            if (base + 1 + address > max_distance) continue;
            const word = words.data[words.offsets_by_length[e.len] +
                @as(u32, e.word_idx) * @as(u32, e.len) ..][0..e.len];
            const out_len = tr.apply(&scratch, word, e.transform_idx);
            // A dictionary reference reproduces the *whole* transformed word:
            // the decoder derives the output length from the transform, not
            // from the copy length we matched.
            if (out_len > max_len or out_len > data.len or out_len < min_len) continue;
            // The command format stores `word length - output length` as a
            // signed 7-bit delta. Transforms that expand a word by more than
            // 64 bytes (or shrink it by more than 63) cannot be written as a
            // single dictionary copy; using them would truncate the delta and
            // desynchronise the command stream. Skip them and let normal LZ77
            // handle the bytes instead.
            const delta = @as(i64, @intCast(e.len)) - @as(i64, @intCast(out_len));
            if (delta < -64 or delta > 63) continue;
            var l: usize = 0;
            while (l < out_len and scratch[l] == data[l]) l += 1;
            if (l != out_len) continue;
            if (best == null or l > best.?.match_len) {
                best = .{
                    .candidate = .{
                        .len = l,
                        .len_code = e.len,
                        .word_idx = e.word_idx,
                        .transform_idx = e.transform_idx,
                        .dict_id = e.dict_id,
                    },
                    .match_len = l,
                    .distance = base + 1 + address,
                };
            }
        }
        return best;
    }
};

/// Dictionary id the decoder will select for the literal context preceding a
/// reference (0 when the set is not context based).
pub fn dictionaryId(set: *const dset.Set, p1: u8, p2: u8, context_lut: []const u8) usize {
    if (!set.context_based) return 0;
    return set.context_map[
        @as(usize, context_lut[p1]) |
            @as(usize, context_lut[256 + @as(usize, p2)])
    ];
}

/// True when the pair selected for this id is the RFC dictionary/transform.
pub fn isBuiltinPair(set: *const dset.Set, dict_id: usize) bool {
    return set.wordFor(dict_id) == &dset.builtin_dictionary and
        set.transformFor(dict_id) == &dset.builtin_transform;
}

/// Everything a match finder needs to query the custom dictionary at a
/// position: the parsed set, its index, the fast built-in LUT, and the current
/// stream geometry (dictionary bytes still in the buffer, total attached size,
/// window).
pub const DictionaryCtx = struct {
    set: *const dset.Set,
    index: *const Index,
    builtin_lut: ?*const static_dict.Lut,
    context_lut: []const u8,
    /// Dictionary bytes still present at the front of the buffer.
    prefix: usize,
    /// Total attached dictionary size (address-space offset used by the
    /// decoder).
    attached: usize,
    max_backward: usize,

    pub fn find(
        self: *const DictionaryCtx,
        data: []const u8,
        stream_pos: usize,
        p1: u8,
        p2: u8,
        min_len: usize,
        max_len: usize,
        max_distance: usize,
    ) ?Index.Found {
        const base = @min(stream_pos, self.max_backward) + self.attached;
        return self.index.find(
            self.set,
            self.builtin_lut,
            data,
            p1,
            p2,
            self.context_lut,
            min_len,
            max_len,
            base,
            max_distance,
        );
    }
};

const testing = std.testing;

test "index over a custom word list finds transformed words" {
    const allocator = testing.allocator;
    var set = dset.Set.init(allocator);
    defer set.deinit();

    // Build a serialized dictionary with two 4-byte words.
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator, &.{ 0x91, 0x00, 0x00 }); // magic, no prefix
    try payload.append(allocator, 1); // one word list
    var bits: [28]u8 = @splat(0);
    bits[0] = 1; // two words of length 4
    try payload.appendSlice(allocator, &bits);
    try payload.appendSlice(allocator, "wxyzWXYZ");
    try payload.append(allocator, 0); // no transform lists
    try payload.append(allocator, 1); // one dictionary
    try payload.append(allocator, 0); // custom words
    try payload.append(allocator, 0); // builtin transforms
    try payload.append(allocator, 0); // no context
    var prefixes = dset.Prefixes{};
    try set.parse(payload.items, &prefixes);

    var index = try Index.build(allocator, &set);
    defer index.deinit();

    const found = index.find(&set, null, "wxyz and more", 0, 0, &.{}, 4, 37, 0, std.math.maxInt(usize)).?;
    try testing.expectEqual(@as(usize, 9), found.match_len); // "wxyz" + " and "
    try testing.expectEqual(@as(u16, 0), found.candidate.word_idx);
    const found2 = index.find(&set, null, "WXYZ", 0, 0, &.{}, 4, 37, 0, std.math.maxInt(usize)).?;
    try testing.expectEqual(@as(u16, 1), found2.candidate.word_idx);
}

test "expanded transforms that do not fit the copy delta are not offered" {
    const allocator = testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);

    try payload.appendSlice(allocator, &.{ 0x91, 0x00, 0x00 }); // magic, no prefix
    try payload.append(allocator, 1); // one word list
    var bits: [28]u8 = @splat(0);
    bits[0] = 1; // two 4-byte words
    try payload.appendSlice(allocator, &bits);
    try payload.appendSlice(allocator, "abcdWXYZ");
    try payload.append(allocator, 1); // one transform list

    // Prefix table: 255 'A's, 255 'B's, and the empty string.
    try payload.appendSlice(allocator, &.{ 1, 2 }); // data_length = 513
    try payload.append(allocator, 255);
    try payload.appendNTimes(allocator, 'A', 255);
    try payload.append(allocator, 255);
    try payload.appendNTimes(allocator, 'B', 255);
    try payload.append(allocator, 0);
    try payload.append(allocator, 2); // two transforms
    try payload.appendSlice(allocator, &.{ 0, 0, 1 }); // A*255 + word + B*255
    try payload.appendSlice(allocator, &.{ 2, 0, 2 }); // identity

    try payload.append(allocator, 1); // one dictionary
    try payload.append(allocator, 0); // words index 0
    try payload.append(allocator, 0); // transforms index 0
    try payload.append(allocator, 0); // no context

    var set = dset.Set.init(allocator);
    defer set.deinit();
    var prefixes = dset.Prefixes{};
    try set.parse(payload.items, &prefixes);

    var index = try Index.build(allocator, &set);
    defer index.deinit();
    var ctx_lut: [512]u8 = @splat(0);

    var expanded: [255 + 4 + 255]u8 = undefined;
    @memset(expanded[0..255], 'A');
    @memcpy(expanded[255..259], "abcd");
    @memset(expanded[259..], 'B');
    // `word_len - output_len` is -510 here, outside the command's signed
    // 7-bit delta. The index must skip this transform instead of wrapping.
    try testing.expect(index.find(
        &set,
        null,
        &expanded,
        0,
        0,
        &ctx_lut,
        4,
        expanded.len,
        0,
        std.math.maxInt(usize),
    ) == null);

    const found = index.find(&set, null, "abcd and more", 0, 0, &ctx_lut, 4, 37, 0, std.math.maxInt(usize)).?;
    try testing.expectEqual(@as(usize, 4), found.match_len);
    try testing.expectEqual(@as(usize, 4), found.candidate.len_code);
    try testing.expectEqual(@as(u8, 1), found.candidate.transform_idx);
}
