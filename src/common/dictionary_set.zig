//! Generic Brotli dictionary and transform sets.
//!
//! Generalizes the single RFC 7932 static dictionary into the multi-dictionary
//! model used by shared dictionaries: several word lists and transform lists
//! can be selected per literal context. The serialized shared dictionary
//! format is parsed here as well.
//!
//! References into the serialized payload are borrowed, not copied; the
//! payload must outlive the set. Instance arrays are owned by the set.

const std = @import("std");
const dictionary = @import("../dictionary/dictionary.zig");
const transform = @import("transform.zig");
const transform_table = @import("transform_table.zig");

pub const MIN_WORD_LENGTH: usize = 4;
pub const MAX_WORD_LENGTH: usize = 31;
pub const NUM_CONTEXTS: usize = 64;
pub const MAX_COMPOUND_DICTS: usize = 15;
/// Maximum size bits per word length admitted by the serialized format.
const MAX_SIZE_BITS: u8 = 15;
/// Magic bytes of the serialized shared dictionary format.
const MAGIC = [2]u8{ 0x91, 0x00 };
const NUM_ENCODED_LENGTHS = MAX_WORD_LENGTH - MIN_WORD_LENGTH + 1;
pub const NUM_TRANSFORM_TYPES: u8 = @intFromEnum(transform.TransformType.shift_all) + 1;

/// One dictionary word list (RFC or custom).
pub const Dictionary = struct {
    size_bits_by_length: [32]u8 = @splat(0),
    offsets_by_length: [32]u32 = @splat(0),
    data: []const u8 = &.{},
    data_size: usize = 0,

    pub fn init(size_bits: [32]u8, data: []const u8) Dictionary {
        var self = Dictionary{ .size_bits_by_length = size_bits, .data = data };
        var pos: u32 = 0;
        for (0..32) |i| {
            self.offsets_by_length[i] = pos;
            const bits = size_bits[i];
            if (bits != 0) pos += @as(u32, @intCast(i)) << @intCast(bits);
        }
        self.data_size = pos;
        return self;
    }

    pub inline fn numWords(self: *const Dictionary, len: usize) u32 {
        if (len >= 32) return 0;
        const bits = self.size_bits_by_length[len];
        return if (bits == 0) 0 else @as(u32, 1) << @intCast(bits);
    }
};

/// One transform list (RFC or custom).
pub const Transform = struct {
    prefix_suffix: []const u8 = &.{},
    prefix_suffix_map: []const u16 = &.{},
    num_transforms: u32 = 0,
    transforms: []const u8 = &.{},
    params: ?[]const u8 = null,
    cut_off: [10]i16 = @splat(-1),

    pub inline fn prefixId(self: *const Transform, i: usize) u8 {
        return self.transforms[i * 3];
    }
    pub inline fn typeId(self: *const Transform, i: usize) u8 {
        return self.transforms[i * 3 + 1];
    }
    pub inline fn suffixId(self: *const Transform, i: usize) u8 {
        return self.transforms[i * 3 + 2];
    }
    pub inline fn shiftParam(self: *const Transform, i: usize) u16 {
        const p = self.params orelse return 0;
        return @as(u16, p[i * 2]) | (@as(u16, p[i * 2 + 1]) << 8);
    }

    /// Applies transform `transform_idx` to `word`, writing to `dst`.
    /// `dst` must provide slack beyond the returned length (the reference
    /// writes continuation bytes of truncated UTF-8 sequences past the word).
    pub fn apply(self: *const Transform, dst: []u8, word: []const u8, transform_idx: usize) usize {
        var idx: usize = 0;
        const t = transform_idx * 3;
        const tt = self.transforms[t + 1];

        // Prefix.
        {
            const off = self.prefix_suffix_map[self.transforms[t]];
            const len = self.prefix_suffix[off];
            @memcpy(dst[idx..][0..len], self.prefix_suffix[off + 1 ..][0..len]);
            idx += len;
        }

        var wlen: i32 = @intCast(word.len);
        var wi: usize = 0;
        if (tt <= @intFromEnum(transform.TransformType.omit_last_9)) {
            wlen -= tt;
        } else if (tt >= @intFromEnum(transform.TransformType.omit_first_1) and
            tt <= @intFromEnum(transform.TransformType.omit_first_9))
        {
            const skip: usize = tt - (@intFromEnum(transform.TransformType.omit_first_1) - 1);
            wi += skip;
            wlen -= @intCast(skip);
        }
        if (wlen > 0) {
            const copy_len: usize = @intCast(wlen);
            @memcpy(dst[idx..][0..copy_len], word[wi..][0..copy_len]);
            idx += copy_len;
        }

        const start = idx - @as(usize, @intCast(@max(wlen, 0)));
        switch (@as(transform.TransformType, @fromBackingInt(tt))) {
            .uppercase_first => {
                if (start < dst.len) _ = toUpperCase(dst[start..]);
            },
            .uppercase_all => {
                var pos: usize = start;
                var remaining: i32 = wlen;
                while (remaining > 0 and pos < dst.len) {
                    const step = toUpperCase(dst[pos..]);
                    pos += step;
                    remaining -= @intCast(step);
                }
            },
            .shift_first => {
                // The reference passes the word length, not the remaining
                // destination capacity: truncated multi-byte sequences at the
                // end of the word must not consume prefix/suffix bytes.
                if (wlen > 0 and start < dst.len) {
                    const end = start + @as(usize, @intCast(wlen));
                    _ = shiftBytes(dst[start..@min(end, dst.len)], self.shiftParam(transform_idx));
                }
            },
            .shift_all => {
                var pos: usize = start;
                var remaining: i32 = wlen;
                const param = self.shiftParam(transform_idx);
                while (remaining > 0 and pos < dst.len) {
                    const end = @min(pos + @as(usize, @intCast(remaining)), dst.len);
                    const step = shiftBytes(dst[pos..end], param);
                    pos += step;
                    remaining -= @intCast(step);
                }
            },
            else => {},
        }

        // Suffix.
        {
            const off = self.prefix_suffix_map[self.transforms[t + 2]];
            const len = self.prefix_suffix[off];
            @memcpy(dst[idx..][0..len], self.prefix_suffix[off + 1 ..][0..len]);
            idx += len;
        }
        return idx;
    }
};

pub fn toUpperCase(p: []u8) usize {
    if (p.len == 0) return 0;
    if (p[0] < 0xC0) {
        p[0] = std.ascii.toUpper(p[0]);
        return 1;
    }
    // An overly simplified uppercasing model for UTF-8, clamped to the slice.
    if (p[0] < 0xE0) {
        if (p.len > 1) p[1] ^= 32;
        return 2;
    }
    if (p.len > 2) p[2] ^= 5;
    return 3;
}

fn shiftBytes(word: []u8, parameter: u16) usize {
    // Limited sign extension: scalar < (1 << 24).
    var scalar: u32 =
        @as(u32, parameter & 0x7FFF) +% (0x1000000 -% (@as(u32, parameter & 0x8000)));
    const w0 = word[0];
    if (w0 < 0x80) {
        scalar += w0;
        word[0] = @intCast(scalar & 0x7F);
        return 1;
    } else if (w0 < 0xC0) {
        return 1;
    } else if (w0 < 0xE0) {
        if (word.len < 2) return 1;
        scalar += (@as(u32, word[1] & 0x3F) | ((@as(u32, w0) & 0x1F) << 6));
        word[0] = @intCast(0xC0 | ((scalar >> 6) & 0x1F));
        word[1] = (word[1] & 0xC0) | @as(u8, @intCast(scalar & 0x3F));
        return 2;
    } else if (w0 < 0xF0) {
        if (word.len < 3) return word.len;
        scalar += (@as(u32, word[2] & 0x3F) | ((@as(u32, word[1]) & 0x3F) << 6) |
            ((@as(u32, w0) & 0x0F) << 12));
        word[0] = @intCast(0xE0 | ((scalar >> 12) & 0x0F));
        word[1] = (word[1] & 0xC0) | @as(u8, @intCast((scalar >> 6) & 0x3F));
        word[2] = (word[2] & 0xC0) | @as(u8, @intCast(scalar & 0x3F));
        return 3;
    } else if (w0 < 0xF8) {
        if (word.len < 4) return word.len;
        scalar += (@as(u32, word[3] & 0x3F) | ((@as(u32, word[2]) & 0x3F) << 6) |
            ((@as(u32, word[1]) & 0x3F) << 12) | ((@as(u32, w0) & 0x07) << 18));
        word[0] = @intCast(0xF0 | ((scalar >> 18) & 0x07));
        word[1] = (word[1] & 0xC0) | @as(u8, @intCast((scalar >> 12) & 0x3F));
        word[2] = (word[2] & 0xC0) | @as(u8, @intCast((scalar >> 6) & 0x3F));
        word[3] = (word[3] & 0xC0) | @as(u8, @intCast(scalar & 0x3F));
        return 4;
    }
    return 1;
}

/// The RFC 7932 dictionary and transform list, exposed through the same
/// interface as custom ones.
pub const builtin_dictionary: Dictionary = .{
    .size_bits_by_length = dictionary.size_bits_by_length,
    .offsets_by_length = dictionary.offsets_by_length,
    .data = dictionary.data,
    .data_size = dictionary.data_size,
};

pub const builtin_transform: Transform = .{
    .prefix_suffix = &transform_table.prefix_suffix,
    .prefix_suffix_map = &transform_table.prefix_suffix_map,
    .num_transforms = transform_table.num_transforms,
    .transforms = transform_table.transforms_data,
    .params = null,
    .cut_off = transform_table.cut_off_transforms,
};

pub const Prefixes = struct {
    items: [MAX_COMPOUND_DICTS][]const u8 = undefined,
    count: usize = 0,

    pub fn append(self: *Prefixes, chunk: []const u8) bool {
        if (chunk.len == 0) return true;
        if (self.count == MAX_COMPOUND_DICTS) return false;
        self.items[self.count] = chunk;
        self.count += 1;
        return true;
    }
};

pub const ParseError = error{
    OutOfMemory,
    InvalidDictionary,
};

/// Reads only the serialized header far enough to tell whether the payload
/// carries custom word or transform lists. Mirrors the reference
/// implementation's "dry parse" and never allocates.
pub fn isCustomStaticDictionary(encoded: []const u8) ParseError!bool {
    var pos: usize = 0;
    if (encoded.len < 2 or encoded[0] != MAGIC[0] or encoded[1] != MAGIC[1]) {
        return error.InvalidDictionary;
    }
    pos += 2;
    const chunk_size = try readVarint32(encoded, &pos);
    if (chunk_size != 0) {
        if (chunk_size > 0x3FFFFFFF) return error.InvalidDictionary;
        if (pos + chunk_size > encoded.len) return error.InvalidDictionary;
        pos += chunk_size;
    }
    const num_word_lists = try readU8(encoded, &pos);
    if (num_word_lists > NUM_CONTEXTS) return error.InvalidDictionary;
    const num_transform_lists = try readU8(encoded, &pos);
    if (num_transform_lists > NUM_CONTEXTS) return error.InvalidDictionary;
    return num_word_lists != 0 or num_transform_lists != 0;
}

/// A complete dictionary set: word lists, transform lists, and the
/// context-dependent selection between them.
pub const Set = struct {
    allocator: std.mem.Allocator,
    initialized: bool = false,
    context_based: bool = false,
    context_map: [NUM_CONTEXTS]u8 = @splat(0),
    num_dictionaries: u8 = 1,
    words_index: [NUM_CONTEXTS]u8 = @splat(0),
    transforms_index: [NUM_CONTEXTS]u8 = @splat(0),
    words: []Dictionary = &.{},
    transforms: []Transform = &.{},

    pub fn init(allocator: std.mem.Allocator) Set {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Set) void {
        const allocator = self.allocator;
        for (self.transforms) |*t| {
            if (t.prefix_suffix_map.len != 0) allocator.free(t.prefix_suffix_map);
        }
        if (self.words.len != 0) allocator.free(self.words);
        if (self.transforms.len != 0) allocator.free(self.transforms);
        self.words = &.{};
        self.transforms = &.{};
        self.initialized = false;
    }

    pub fn hasCustomLists(self: *const Set) bool {
        return self.words.len != 0 or self.transforms.len != 0;
    }

    pub fn wordFor(self: *const Set, dict_id: usize) *const Dictionary {
        if (dict_id >= self.num_dictionaries) return &builtin_dictionary;
        const index = self.words_index[dict_id];
        if (index >= self.words.len) return &builtin_dictionary;
        return &self.words[index];
    }

    pub fn transformFor(self: *const Set, dict_id: usize) *const Transform {
        if (dict_id >= self.num_dictionaries) return &builtin_transform;
        const index = self.transforms_index[dict_id];
        if (index >= self.transforms.len) return &builtin_transform;
        return &self.transforms[index];
    }

    /// Parses one serialized shared dictionary payload. Prefix chunks are
    /// appended to `prefixes`; word and transform lists become owned by the
    /// set. The payload itself is referenced and must outlive the set.
    pub fn parse(self: *Set, encoded: []const u8, prefixes: *Prefixes) ParseError!void {
        const allocator = self.allocator;
        if (self.hasCustomLists()) return error.InvalidDictionary;
        // Prefix chunks are appended only after the whole payload validated.
        var parsed_prefixes = Prefixes{};

        var pos: usize = 0;
        if (encoded.len < 2 or encoded[0] != MAGIC[0] or encoded[1] != MAGIC[1]) {
            return error.InvalidDictionary;
        }
        pos += 2;

        // LZ77 prefix dictionary.
        const chunk_size = try readVarint32(encoded, &pos);
        if (chunk_size != 0) {
            if (chunk_size > 0x3FFFFFFF) return error.InvalidDictionary;
            if (pos + chunk_size > encoded.len) return error.InvalidDictionary;
            if (!parsed_prefixes.append(encoded[pos..][0..chunk_size])) return error.InvalidDictionary;
            pos += chunk_size;
        }

        // Word lists.
        const num_word_lists = try readU8(encoded, &pos);
        if (num_word_lists > NUM_CONTEXTS) return error.InvalidDictionary;
        var words_instances: []Dictionary = &.{};
        defer if (words_instances.len != 0) allocator.free(words_instances);
        if (num_word_lists != 0) {
            words_instances = allocator.alloc(Dictionary, num_word_lists) catch return error.OutOfMemory;
            for (words_instances) |*w| w.* = .{};
            for (words_instances) |*w| {
                w.* = try parseWordList(encoded, &pos);
            }
        }

        // Transform lists.
        const num_transform_lists = try readU8(encoded, &pos);
        if (num_transform_lists > NUM_CONTEXTS) return error.InvalidDictionary;
        var transforms_instances: []Transform = &.{};
        defer {
            // Release every per-list map, including the ones belonging to
            // lists parsed before a later list failed validation.
            if (transforms_instances.len != 0) {
                for (transforms_instances) |*t| {
                    if (t.prefix_suffix_map.len != 0) allocator.free(t.prefix_suffix_map);
                }
                allocator.free(transforms_instances);
            }
        }
        if (num_transform_lists != 0) {
            transforms_instances = allocator.alloc(Transform, num_transform_lists) catch return error.OutOfMemory;
            for (transforms_instances) |*t| t.* = .{};
            for (transforms_instances) |*t| {
                t.* = try parseTransformList(allocator, encoded, &pos);
            }
        }

        // Dictionary selection.
        var num_dictionaries: u8 = 1;
        var context_based = false;
        var context_map: [NUM_CONTEXTS]u8 = @splat(0);
        var words_index: [NUM_CONTEXTS]u8 = @splat(0);
        var transforms_index: [NUM_CONTEXTS]u8 = @splat(0);
        if (num_word_lists != 0 or num_transform_lists != 0) {
            num_dictionaries = try readU8(encoded, &pos);
            if (num_dictionaries == 0 or num_dictionaries > NUM_CONTEXTS) return error.InvalidDictionary;
            var i: usize = 0;
            while (i < num_dictionaries) : (i += 1) {
                words_index[i] = try readU8(encoded, &pos);
                if (words_index[i] > num_word_lists) return error.InvalidDictionary;
                transforms_index[i] = try readU8(encoded, &pos);
                if (transforms_index[i] > num_transform_lists) return error.InvalidDictionary;
            }
            const bool_byte = try readU8(encoded, &pos);
            if (bool_byte > 1) return error.InvalidDictionary;
            context_based = bool_byte != 0;
            if (context_based) {
                for (&context_map) |*v| {
                    v.* = try readU8(encoded, &pos);
                    if (v.* >= num_dictionaries) return error.InvalidDictionary;
                }
            }
        }

        // Commit. Prefix chunks must fit before any owned state is published,
        // so a caller-supplied near-full `Prefixes` cannot leave a partially
        // committed set behind.
        if (prefixes.count + parsed_prefixes.count > MAX_COMPOUND_DICTS) {
            return error.InvalidDictionary;
        }
        self.words = words_instances;
        words_instances = &.{};
        self.transforms = transforms_instances;
        transforms_instances = &.{};
        self.num_dictionaries = num_dictionaries;
        self.context_based = context_based;
        self.context_map = context_map;
        self.words_index = words_index;
        self.transforms_index = transforms_index;
        self.initialized = true;
        for (parsed_prefixes.items[0..parsed_prefixes.count]) |part| {
            std.debug.assert(prefixes.append(part));
        }
    }
};

fn readU8(encoded: []const u8, pos: *usize) ParseError!u8 {
    if (pos.* + 1 > encoded.len) return error.InvalidDictionary;
    const v = encoded[pos.*];
    pos.* += 1;
    return v;
}

fn readU16(encoded: []const u8, pos: *usize) ParseError!u16 {
    if (pos.* + 2 > encoded.len) return error.InvalidDictionary;
    const v = std.mem.readInt(u16, encoded[pos.*..][0..2], .little);
    pos.* += 2;
    return v;
}

fn readVarint32(encoded: []const u8, pos: *usize) ParseError!u32 {
    var result: u32 = 0;
    var shift: u5 = 0;
    var num: usize = 0;
    while (true) : (num += 1) {
        if (pos.* >= encoded.len) return error.InvalidDictionary;
        const byte = encoded[pos.*];
        pos.* += 1;
        if (num == 4 and byte > 15) return error.InvalidDictionary;
        result |= @as(u32, byte & 127) << shift;
        if (byte < 128) return result;
        shift += 7;
    }
}

fn parseWordList(encoded: []const u8, pos: *usize) ParseError!Dictionary {
    var bits: [32]u8 = @splat(0);
    if (pos.* + NUM_ENCODED_LENGTHS > encoded.len) return error.InvalidDictionary;
    @memcpy(bits[MIN_WORD_LENGTH..][0..NUM_ENCODED_LENGTHS], encoded[pos.*..][0..NUM_ENCODED_LENGTHS]);
    pos.* += NUM_ENCODED_LENGTHS;
    for (bits[MIN_WORD_LENGTH..][0..NUM_ENCODED_LENGTHS]) |b| {
        if (b > MAX_SIZE_BITS) return error.InvalidDictionary;
    }
    var data_size: usize = 0;
    for (0..32) |i| {
        if (bits[i] != 0) data_size += @as(usize, i) << @intCast(bits[i]);
    }
    if (data_size > encoded.len - pos.*) return error.InvalidDictionary;
    const data = encoded[pos.*..][0..data_size];
    pos.* += data_size;
    return Dictionary.init(bits, data);
}

fn parseTransformList(allocator: std.mem.Allocator, encoded: []const u8, pos: *usize) ParseError!Transform {
    var self = Transform{};

    // Prefix/suffix table: length-prefixed strings terminated by an empty one.
    const data_length = try readU16(encoded, pos);
    if (data_length < 1) return error.InvalidDictionary;
    if (pos.* + data_length >= encoded.len) return error.InvalidDictionary;
    self.prefix_suffix = encoded[pos.*..][0..data_length];
    {
        var map: [256]u16 = undefined;
        var count: usize = 0;
        var offset: usize = 0;
        while (true) {
            const stringlet_len = encoded[pos.* + offset];
            map[count] = @intCast(offset);
            count += 1;
            offset += 1;
            if (stringlet_len == 0) {
                if (offset == data_length) break;
                return error.InvalidDictionary;
            }
            if (count > 255) return error.InvalidDictionary;
            offset += stringlet_len;
            if (offset >= data_length) return error.InvalidDictionary;
        }
        const map_copy = allocator.dupe(u16, map[0..count]) catch return error.OutOfMemory;
        self.prefix_suffix_map = map_copy;
    }
    pos.* += data_length;
    errdefer if (self.prefix_suffix_map.len != 0) allocator.free(self.prefix_suffix_map);

    const num_transforms = try readU8(encoded, pos);
    self.num_transforms = num_transforms;
    if (pos.* + @as(usize, num_transforms) * 3 > encoded.len) return error.InvalidDictionary;
    self.transforms = encoded[pos.*..][0 .. @as(usize, num_transforms) * 3];
    pos.* += @as(usize, num_transforms) * 3;

    var has_params = false;
    var i: usize = 0;
    while (i < num_transforms) : (i += 1) {
        const prefix_id = self.prefixId(i);
        const tt = self.typeId(i);
        const suffix_id = self.suffixId(i);
        if (prefix_id >= self.prefix_suffix_map.len) return error.InvalidDictionary;
        if (tt >= NUM_TRANSFORM_TYPES) return error.InvalidDictionary;
        if (suffix_id >= self.prefix_suffix_map.len) return error.InvalidDictionary;
        if (tt == @intFromEnum(transform.TransformType.shift_first) or
            tt == @intFromEnum(transform.TransformType.shift_all))
        {
            has_params = true;
        }
    }
    if (has_params) {
        if (pos.* + @as(usize, num_transforms) * 2 > encoded.len) return error.InvalidDictionary;
        self.params = encoded[pos.*..][0 .. @as(usize, num_transforms) * 2];
        pos.* += @as(usize, num_transforms) * 2;
        i = 0;
        while (i < num_transforms) : (i += 1) {
            const tt = self.typeId(i);
            if (tt != @intFromEnum(transform.TransformType.shift_first) and
                tt != @intFromEnum(transform.TransformType.shift_all))
            {
                if (self.params.?[i * 2] != 0 or self.params.?[i * 2 + 1] != 0) {
                    return error.InvalidDictionary;
                }
            }
        }
    }

    // Cut-off transforms: index of ["", OMIT_LAST_#, ""].
    self.cut_off = @splat(-1);
    i = 0;
    while (i < num_transforms) : (i += 1) {
        const tt = self.typeId(i);
        if (tt > @intFromEnum(transform.TransformType.omit_last_9)) continue;
        const prefix = prefixOfTransform(&self, i);
        const suffix = suffixOfTransform(&self, i);
        if (prefix.len == 0 and suffix.len == 0 and self.cut_off[tt] == -1) {
            self.cut_off[tt] = @intCast(i);
        }
    }
    return self;
}

pub fn prefixOfTransform(t: *const Transform, i: usize) []const u8 {
    const off = t.prefix_suffix_map[t.prefixId(i)];
    const len = t.prefix_suffix[off];
    return t.prefix_suffix[off + 1 ..][0..len];
}

pub fn suffixOfTransform(t: *const Transform, i: usize) []const u8 {
    const off = t.prefix_suffix_map[t.suffixId(i)];
    const len = t.prefix_suffix[off];
    return t.prefix_suffix[off + 1 ..][0..len];
}

const testing = std.testing;

test "builtin instances match the RFC tables" {
    try testing.expectEqual(@as(u32, 121), builtin_transform.num_transforms);
    try testing.expectEqual(@as(u32, 122784), builtin_dictionary.data_size);
    var buf: [512]u8 = undefined;
    const n = builtin_transform.apply(&buf, "world", transform_table.cut_off_transforms[0]);
    try testing.expectEqualStrings("world", buf[0..n]);
}

test "generic transform handles uppercase and shift" {
    var buf: [512]u8 = undefined;
    // RFC transform 44 is "" + UPPERCASE_ALL + "".
    const n = builtin_transform.apply(&buf, "world", 44);
    try testing.expectEqualStrings("WORLD", buf[0..n]);
    const m = builtin_transform.apply(&buf, "\xE5", 44);
    try testing.expectEqual(@as(usize, 1), m);
}

fn buildTestDictionary(allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, &MAGIC);
    try out.append(allocator, 3); // prefix length
    try out.appendSlice(allocator, "abc");
    try out.append(allocator, 1); // one word list
    var bits: [NUM_ENCODED_LENGTHS]u8 = @splat(0);
    bits[0] = 1; // two 4-byte words
    try out.appendSlice(allocator, &bits);
    try out.appendSlice(allocator, "wxyzWXYZ");
    try out.append(allocator, 0); // no transform lists
    // custom lists present: dictionary selection follows
    try out.append(allocator, 1); // one dictionary
    try out.append(allocator, 0); // words index 0
    try out.append(allocator, 0); // transforms index 0 (== count -> builtin)
    try out.append(allocator, 0); // no context
    return out.toOwnedSlice(allocator);
}

test "parse a serialized dictionary with a custom word list" {
    const allocator = testing.allocator;
    const encoded = try buildTestDictionary(allocator);
    defer allocator.free(encoded);

    var set = Set.init(allocator);
    defer set.deinit();
    var prefixes = Prefixes{};
    try set.parse(encoded, &prefixes);
    try testing.expect(set.initialized);
    try testing.expectEqual(@as(usize, 1), prefixes.count);
    try testing.expectEqualStrings("abc", prefixes.items[0]);
    try testing.expectEqual(@as(usize, 1), set.words.len);
    try testing.expectEqual(@as(u32, 2), set.words[0].numWords(4));
    try testing.expectEqualStrings("wxyz", set.words[0].data[0..4]);
    try testing.expect(set.wordFor(0) == &set.words[0]);
    try testing.expect(set.transformFor(0) == &builtin_transform);
}

test "serialized dictionary rejects malformed input" {
    const allocator = testing.allocator;
    var set = Set.init(allocator);
    defer set.deinit();

    var prefixes = Prefixes{};
    try testing.expectError(error.InvalidDictionary, set.parse("", &prefixes));
    try testing.expectError(error.InvalidDictionary, set.parse(&.{ 0x91, 0x00 }, &prefixes));
    // Magic and a zero prefix length, but the word-list count is missing.
    try testing.expectError(error.InvalidDictionary, set.parse(&.{ 0x91, 0x00, 0x00 }, &prefixes));
    // Wrong magic.
    try testing.expectError(error.InvalidDictionary, set.parse(&.{ 0x90, 0x00, 0x00, 0x00 }, &prefixes));
    // Declared prefix longer than the payload.
    var short: [8]u8 = @splat(0);
    short[0] = 0x91;
    short[1] = 0x00;
    short[2] = 10;
    try testing.expectError(error.InvalidDictionary, set.parse(&short, &prefixes));
    try testing.expect(!set.initialized);
    try testing.expectEqual(@as(usize, 0), prefixes.count);
}

test "shift transforms use the word length, not buffer capacity" {
    var tr = Transform{
        .prefix_suffix = &[_]u8{0},
        .prefix_suffix_map = &[_]u16{0},
        .num_transforms = 1,
        .transforms = &[_]u8{ 0, @intFromEnum(transform.TransformType.shift_all), 0 },
        .params = &[_]u8{ 1, 0 },
    };
    var dst: [64]u8 = undefined;

    // A two-byte truncated three-byte sequence must be left untouched, as in
    // the reference implementation (Shift returns the word length).
    const word = [_]u8{ 0xE5, 0xA0 };
    @memcpy(dst[0..2], &word);
    const n = tr.apply(&dst, &word, 0);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualSlices(u8, &word, dst[0..n]);

    const short_word = [_]u8{0xE5};
    @memcpy(dst[0..1], &short_word);
    const m = tr.apply(&dst, &short_word, 0);
    try testing.expectEqual(@as(usize, 1), m);
    try testing.expectEqualSlices(u8, &short_word, dst[0..m]);
}

test "max-size transform output fits encoder and decoder scratch slack" {
    var prefix_suffix: [513]u8 = undefined;
    prefix_suffix[0] = 255;
    @memset(prefix_suffix[1..256], 'A');
    prefix_suffix[256] = 255;
    @memset(prefix_suffix[257..512], 'B');
    prefix_suffix[512] = 0;

    var tr = Transform{
        .prefix_suffix = &prefix_suffix,
        .prefix_suffix_map = &[_]u16{ 0, 256, 512 },
        .num_transforms = 1,
        .transforms = &[_]u8{ 0, @intFromEnum(transform.TransformType.identity), 1 },
    };
    var word: [MAX_WORD_LENGTH]u8 = undefined;
    @memset(&word, 'x');
    // Encoder custom-dictionary scratch is 600 bytes; the decoder reserves
    // RING_BUFFER_SLACK-1 bytes past a maximal transformed word.
    var dst: [600]u8 = undefined;
    const n = tr.apply(&dst, &word, 0);
    try testing.expectEqual(@as(usize, 255 + MAX_WORD_LENGTH + 255), n);
    try testing.expectEqual(@as(u8, 'A'), dst[0]);
    try testing.expectEqual(@as(u8, 'A'), dst[254]);
    try testing.expectEqualSlices(u8, &word, dst[255..][0..MAX_WORD_LENGTH]);
    try testing.expectEqual(@as(u8, 'B'), dst[255 + MAX_WORD_LENGTH]);
    try testing.expectEqual(@as(u8, 'B'), dst[n - 1]);
}

test "transform parse failure releases earlier prefix/suffix maps" {
    const allocator = testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator, &MAGIC);
    try payload.append(allocator, 0); // no prefix
    try payload.append(allocator, 0); // no word lists
    try payload.append(allocator, 2); // two transform lists

    // Valid list: one empty prefix/suffix string, one identity transform.
    try payload.appendSlice(allocator, &.{ 1, 0 }); // data_length = 1
    try payload.append(allocator, 0); // empty string terminator
    try payload.append(allocator, 1); // one transform
    try payload.appendSlice(allocator, &.{ 0, 0, 0 });

    // Second list is validly framed but references a missing prefix string.
    try payload.appendSlice(allocator, &.{ 1, 0 });
    try payload.append(allocator, 0);
    try payload.append(allocator, 1);
    try payload.appendSlice(allocator, &.{ 9, 0, 0 });

    var set = Set.init(allocator);
    defer set.deinit();
    var prefixes = Prefixes{};
    try testing.expectError(error.InvalidDictionary, set.parse(payload.items, &prefixes));
    try testing.expect(!set.initialized);
}

test "isCustomStaticDictionary mirrors the reference dry parse" {
    const allocator = testing.allocator;
    const encoded = try buildTestDictionary(allocator);
    defer allocator.free(encoded);
    try testing.expect(try isCustomStaticDictionary(encoded));

    const prefix_only = [_]u8{ 0x91, 0x00, 3, 'a', 'b', 'c', 0, 0 };
    try testing.expect(!try isCustomStaticDictionary(&prefix_only));

    try testing.expectError(error.InvalidDictionary, isCustomStaticDictionary(""));
    try testing.expectError(error.InvalidDictionary, isCustomStaticDictionary(&[_]u8{ 0x91, 0x00 }));
}

test "parse context-based dictionary selection" {
    const allocator = testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator, &MAGIC);
    try payload.append(allocator, 0); // no prefix
    try payload.append(allocator, 2); // two word lists
    var bits: [NUM_ENCODED_LENGTHS]u8 = @splat(0);
    bits[0] = 1; // two 4-byte words each
    try payload.appendSlice(allocator, &bits);
    try payload.appendSlice(allocator, "aaaabbbb");
    try payload.appendSlice(allocator, &bits);
    try payload.appendSlice(allocator, "ccccdddd");
    try payload.append(allocator, 0); // no transform lists
    try payload.append(allocator, 2); // two dictionaries
    try payload.appendSlice(allocator, &.{ 0, 0 }); // words 0, builtin transforms
    try payload.appendSlice(allocator, &.{ 1, 0 }); // words 1, builtin transforms
    try payload.append(allocator, 1); // context based
    for (0..NUM_CONTEXTS) |i| try payload.append(allocator, if (i < 32) 0 else 1);

    var set = Set.init(allocator);
    defer set.deinit();
    var prefixes = Prefixes{};
    try set.parse(payload.items, &prefixes);

    try testing.expect(set.initialized);
    try testing.expect(set.context_based);
    try testing.expectEqual(@as(u8, 2), set.num_dictionaries);
    try testing.expectEqualStrings("aaaabbbb", set.wordFor(0).data);
    try testing.expectEqualStrings("ccccdddd", set.wordFor(1).data);
    try testing.expect(set.transformFor(0) == &builtin_transform);
    try testing.expect(set.transformFor(1) == &builtin_transform);
}
