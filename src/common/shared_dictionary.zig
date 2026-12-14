//! Shared and compound dictionary support.
//!
//! Provides container structures for raw and serialized dictionaries that can
//! be attached to the encoder and decoder to establish shared match contexts.
//! Serialized payloads may carry LZ77 prefix chunks as well as custom word and
//! transform lists selected by literal context.

const std = @import("std");
const dictionary_set = @import("dictionary_set.zig");

/// Practical maximum number of prefix dictionary chunks (matches the
/// reference implementation).
pub const MAX_COMPOUND_DICTS: usize = dictionary_set.MAX_COMPOUND_DICTS;

/// Largest raw/prefix dictionary this library accepts. The reference decoder
/// addresses compounds with a signed 32-bit total, so the representable limit
/// is `INT32_MAX` (2 GiB - 1 byte) on every host.
pub const MAX_RAW_DICT_SIZE: usize = std.math.maxInt(i32);

/// Type tag for dictionary data attached to a shared dictionary instance.
pub const SharedDictionaryType = enum(u8) {
    raw = 0,
    /// Serialized dictionary payload (prefix chunks, word/transform lists,
    /// context map). Parsed by `SharedDictionary.attach`.
    serialized = 1,
};

pub const DictionarySet = dictionary_set.Set;

/// A shared dictionary holding reference data across streams.
pub const SharedDictionary = struct {
    allocator: std.mem.Allocator,
    prefixes: [MAX_COMPOUND_DICTS][]const u8 = undefined,
    prefix_count: usize = 0,
    total_size: usize = 0,
    /// Custom word/transform configuration from serialized payloads.
    set: DictionarySet,

    /// Initializes a new, empty shared dictionary instance.
    pub fn init(allocator: std.mem.Allocator) SharedDictionary {
        return .{
            .allocator = allocator,
            .prefix_count = 0,
            .total_size = 0,
            .set = DictionarySet.init(allocator),
        };
    }

    /// Releases any held resources. Prefix data itself is referenced, not
    /// owned; instance arrays parsed from serialized payloads are freed.
    pub fn deinit(self: *SharedDictionary) void {
        self.clear();
    }

    /// Clears all attached dictionary chunks.
    pub fn clear(self: *SharedDictionary) void {
        self.set.deinit();
        self.prefix_count = 0;
        self.total_size = 0;
    }

    fn appendPrefix(self: *SharedDictionary, data: []const u8) bool {
        if (data.len == 0) return true; // soft no-op
        if (self.prefix_count >= MAX_COMPOUND_DICTS) return false;
        if (data.len > MAX_RAW_DICT_SIZE) return false;
        // Subtraction form avoids `usize` overflow on 32-bit hosts, where the
        // limit and a slice length can both approach 2^31.
        if (data.len > MAX_RAW_DICT_SIZE - self.total_size) return false;
        self.prefixes[self.prefix_count] = data;
        self.prefix_count += 1;
        self.total_size += data.len;
        return true;
    }

    /// Attaches a dictionary chunk to the shared dictionary.
    /// Data is referenced (not copied) and must outlive the dictionary and any
    /// codec operations.
    pub fn attach(self: *SharedDictionary, dict_type: SharedDictionaryType, data: []const u8) bool {
        switch (dict_type) {
            .raw => return self.appendPrefix(data),
            .serialized => {
                // The reference permits compound (prefix) dictionaries after
                // a custom static dictionary, but refuses a second custom one.
                const incoming_custom = dictionary_set.isCustomStaticDictionary(data) catch return false;
                if (incoming_custom and self.set.hasCustomLists()) return false;

                var parsed_prefixes = dictionary_set.Prefixes{};
                var parsed = DictionarySet.init(self.allocator);
                parsed.parse(data, &parsed_prefixes) catch {
                    parsed.deinit();
                    return false;
                };

                const saved_count = self.prefix_count;
                const saved_total = self.total_size;
                for (parsed_prefixes.items[0..parsed_prefixes.count]) |part| {
                    if (!self.appendPrefix(part)) {
                        self.prefix_count = saved_count;
                        self.total_size = saved_total;
                        parsed.deinit();
                        return false;
                    }
                }
                if (parsed.hasCustomLists()) {
                    self.set.deinit();
                    self.set = parsed;
                } else {
                    // Prefix-only payload: keep an existing custom word /
                    // transform configuration (the encoder and decoder must
                    // both retain it to stay interoperable).
                    parsed.deinit();
                }
                return true;
            },
        }
    }

    /// Returns the number of chunks attached.
    pub fn numChunks(self: *const SharedDictionary) usize {
        return self.prefix_count;
    }

    /// Returns the chunk at `index`, or null if out of range.
    pub fn chunk(self: *const SharedDictionary, index: usize) ?[]const u8 {
        if (index >= self.prefix_count) return null;
        return self.prefixes[index];
    }

    /// Returns the combined size of all attached chunks in bytes.
    pub fn totalSize(self: *const SharedDictionary) usize {
        return self.total_size;
    }

    /// Returns true when a serialized payload configured custom word or
    /// transform lists.
    pub fn hasCustomDictionary(self: *const SharedDictionary) bool {
        return self.set.hasCustomLists();
    }
};

test "shared dictionary attach and query" {
    var dict = SharedDictionary.init(std.testing.allocator);
    defer dict.deinit();

    try std.testing.expectEqual(@as(usize, 0), dict.numChunks());
    try std.testing.expectEqual(@as(usize, 0), dict.totalSize());

    const c1 = "sample prefix dictionary data";
    const c2 = "second prefix chunk";

    try std.testing.expect(dict.attach(.raw, c1));
    try std.testing.expect(dict.attach(.raw, c2));
    try std.testing.expectEqual(@as(usize, 2), dict.numChunks());
    try std.testing.expectEqual(c1.len + c2.len, dict.totalSize());
    try std.testing.expectEqualStrings(c1, dict.chunk(0).?);
    try std.testing.expectEqualStrings(c2, dict.chunk(1).?);
    try std.testing.expect(dict.chunk(2) == null);

    dict.clear();
    try std.testing.expectEqual(@as(usize, 0), dict.numChunks());
}

test "prefix size checks use subtraction, not addition" {
    var dict = SharedDictionary.init(std.testing.allocator);
    defer dict.deinit();

    // Simulate a nearly full dictionary; the check must reject the chunk
    // without overflowing `usize` on 32-bit hosts.
    dict.total_size = MAX_RAW_DICT_SIZE - 4;
    try std.testing.expect(!dict.appendPrefix("hello"));
    try std.testing.expectEqual(MAX_RAW_DICT_SIZE - 4, dict.totalSize());
    try std.testing.expectEqual(@as(usize, 0), dict.numChunks());

    // Exactly filling the address space is accepted.
    dict.total_size = MAX_RAW_DICT_SIZE - 5;
    try std.testing.expect(dict.appendPrefix("hello"));
    try std.testing.expectEqual(MAX_RAW_DICT_SIZE, dict.totalSize());
    try std.testing.expectEqual(@as(usize, 1), dict.numChunks());
}

test "serialized dictionary attaches prefixes and rejects garbage" {
    var dict = SharedDictionary.init(std.testing.allocator);
    defer dict.deinit();

    // Minimal serialized payload: magic, 3-byte prefix, no custom lists.
    const encoded = [_]u8{ 0x91, 0x00, 3, 'a', 'b', 'c', 0, 0 };
    try std.testing.expect(dict.attach(.serialized, &encoded));
    try std.testing.expectEqual(@as(usize, 1), dict.numChunks());
    try std.testing.expectEqualStrings("abc", dict.chunk(0).?);
    try std.testing.expect(!dict.hasCustomDictionary());

    var bad = SharedDictionary.init(std.testing.allocator);
    defer bad.deinit();
    try std.testing.expect(!bad.attach(.serialized, &[_]u8{ 0x00, 0x00 }));
    try std.testing.expectEqual(@as(usize, 0), bad.numChunks());
}

fn appendCustomWordListPayload(out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try out.appendSlice(allocator, &[_]u8{ 0x91, 0x00, 0 });
    try out.append(allocator, 1); // one word list
    var bits: [28]u8 = @splat(0);
    bits[0] = 1; // two words of length 4
    try out.appendSlice(allocator, &bits);
    try out.appendSlice(allocator, "wxyzwxyz");
    try out.append(allocator, 0); // no transform lists
    try out.append(allocator, 1); // one dictionary
    try out.append(allocator, 0); // custom words
    try out.append(allocator, 0); // built-in transforms (index == count)
    try out.append(allocator, 0); // no context map
}

test "prefix-only serialized payload preserves a custom configuration" {
    const allocator = std.testing.allocator;
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(allocator);
    try appendCustomWordListPayload(&encoded, allocator);

    var dict = SharedDictionary.init(allocator);
    defer dict.deinit();
    try std.testing.expect(dict.attach(.serialized, encoded.items));
    try std.testing.expect(dict.hasCustomDictionary());
    try std.testing.expectEqualStrings("wxyzwxyz", dict.set.wordFor(0).data);

    const prefix_only = [_]u8{ 0x91, 0x00, 3, 'a', 'b', 'c', 0, 0 };
    try std.testing.expect(dict.attach(.serialized, &prefix_only));
    try std.testing.expect(dict.hasCustomDictionary());
    try std.testing.expectEqualStrings("abc", dict.chunk(0).?);

    // A second custom static dictionary is rejected, and a malformed payload
    // must not disturb the state that was already attached.
    try std.testing.expect(!dict.attach(.serialized, encoded.items));
    const broken = [_]u8{ 0x91, 0x00, 4, 'a', 'b' };
    try std.testing.expect(!dict.attach(.serialized, &broken));
    try std.testing.expectEqual(@as(usize, 1), dict.numChunks());
    try std.testing.expect(dict.hasCustomDictionary());
    try std.testing.expectEqualStrings("wxyzwxyz", dict.set.wordFor(0).data);
}
