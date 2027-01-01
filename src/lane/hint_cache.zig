//! hint_cache: a cache in fixed memory for one process, whose index only hints.
//!
//! A slot of the index has 16 bytes: a hash of the key, and where its record may be.
//! It is never trusted. `get` compares the whole key, checks the CRC32C of the record,
//! and looks last whether the segment was recycled meanwhile, so an old or torn slot
//! is a miss and never a wrong value. Records go one after the other into segments.
//! When all are full, the oldest is given up as a whole by a new generation number,
//! and no slot has to be found for that, except when the numbers start again. `get` takes no lock. Neither does `put` wait:
//! while another one writes, it returns `.busy` and stores nothing.

const std = @import("std");
const layout = @import("../layout.zig");
const Allocator = std.mem.Allocator;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const Atomic = std.atomic.Value;

pub const MAX_BUCKETS: usize = 1 << 24;
pub const MAX_SEGMENTS: usize = 1 << 16;
pub const SLOTS_PER_BUCKET: usize = 4;
/// CRC, generation, length of the key, and length of the value.
const HEADER_WORDS: usize = 4;
const WORD_BYTES = @sizeOf(u32);

pub const Slot = extern struct {
    tag: Atomic(u64),
    /// The generation in the upper half, and the first word of the record in the lower
    /// one. Generation 0 is never used, so 0 is an empty slot.
    location: Atomic(u64),
};

const Bucket = extern struct { slots: [SLOTS_PER_BUCKET]Slot align(layout.CACHE_LINE_BYTES) };

comptime {
    layout.assertFits(Slot, 16);
    layout.assertTight(Slot);
    layout.assertFitsCacheLine(Bucket);
}

pub const Options = struct {
    /// A power of two. Each bucket has `SLOTS_PER_BUCKET` slots.
    buckets: usize = 1024,
    segments: usize = 8,
    /// A multiple of 4. No record is larger, which has 16 bytes besides key and value.
    segment_bytes: usize = 256 * 1024,
};

pub const Put = enum {
    stored,
    /// Another `put` was at work.
    busy,
    /// The record does not fit in a segment.
    too_large,
};

pub const HintCache = struct {
    buckets: []Bucket,
    generations: []Atomic(u32),
    words: []u32,
    segment_words: usize,
    is_writing: Atomic(bool) = .init(false),
    /// Only for the one that writes: the segment that is filled, how much of it is,
    /// and which slot of a full bucket goes next.
    active: usize = 0,
    used: usize = 0,
    victim: usize = 0,

    pub fn init(gpa: Allocator, options: Options) (Allocator.Error || error{InvalidOptions})!HintCache {
        const segment_words = options.segment_bytes / WORD_BYTES;
        if (options.buckets == 0 or options.buckets > MAX_BUCKETS or !std.math.isPowerOfTwo(options.buckets) or
            options.segments < 2 or options.segments > MAX_SEGMENTS or
            options.segment_bytes % WORD_BYTES != 0 or segment_words <= HEADER_WORDS) return error.InvalidOptions;
        const word_count = std.math.mul(usize, segment_words, options.segments) catch return error.InvalidOptions;
        if (word_count > std.math.maxInt(u32)) return error.InvalidOptions;

        const buckets = try gpa.alloc(Bucket, options.buckets);
        errdefer gpa.free(buckets);
        const generations = try gpa.alloc(Atomic(u32), options.segments);
        errdefer gpa.free(generations);
        const words = try gpa.alloc(u32, word_count);
        for (buckets) |*bucket| for (&bucket.slots) |*slot| {
            slot.* = .{ .tag = .init(0), .location = .init(0) };
        };
        @memset(generations, .init(1));
        @memset(words, 0);
        return .{ .buckets = buckets, .generations = generations, .words = words, .segment_words = segment_words };
    }

    pub fn deinit(self: *HintCache, gpa: Allocator) void {
        gpa.free(self.buckets);
        gpa.free(self.generations);
        gpa.free(self.words);
        self.* = undefined;
    }

    pub fn assertInvariants(self: *const HintCache) void {
        std.debug.assert(self.active < self.generations.len);
        std.debug.assert(self.used <= self.segment_words);
        std.debug.assert(self.words.len == self.generations.len * self.segment_words);
    }

    /// The value of `key` in the start of `buffer`, or null. What is in `buffer` after
    /// anything but a value means nothing.
    pub fn get(self: *const HintCache, key: []const u8, buffer: []u8) error{NoSpaceLeft}!?[]const u8 {
        return self.getTagged(tagOf(key), key, buffer);
    }

    /// Stores a copy, which replaces an older value of `key`.
    pub fn put(self: *HintCache, key: []const u8, value: []const u8) Put {
        return self.putTagged(tagOf(key), key, value);
    }

    fn tagOf(key: []const u8) u64 {
        return std.hash.Wyhash.hash(0, key);
    }

    fn bucketOf(self: *const HintCache, tag: u64) *Bucket {
        return &self.buckets[@intCast(tag & (self.buckets.len - 1))];
    }

    fn getTagged(self: *const HintCache, tag: u64, key: []const u8, buffer: []u8) error{NoSpaceLeft}!?[]const u8 {
        for (&self.bucketOf(tag).slots) |*slot| {
            if (slot.tag.load(.acquire) != tag) continue;
            if (try self.read(slot.location.load(.acquire), key, buffer)) |value| return value;
        }
        return null;
    }

    /// The segment and the generation that a slot means, or null when it is empty or
    /// the segment has another generation by now.
    fn liveSegment(self: *const HintCache, location: u64) ?usize {
        const generation: u32 = @truncate(location >> 32);
        if (generation == 0) return null;
        const segment = @as(u32, @truncate(location)) / self.segment_words;
        return if (self.generations[segment].load(.acquire) == generation) segment else null;
    }

    fn read(self: *const HintCache, location: u64, key: []const u8, buffer: []u8) error{NoSpaceLeft}!?[]const u8 {
        const segment = self.liveSegment(location) orelse return null;
        const end = (segment + 1) * self.segment_words;
        const at: usize = @as(u32, @truncate(location));
        if (end - at < HEADER_WORDS) return null;
        var header: [HEADER_WORDS]u32 = undefined;
        for (&header, self.words[at..][0..HEADER_WORDS]) |*to, *from| to.* = @atomicLoad(u32, from, .acquire);
        const wanted_crc, const generation, const key_len, const value_len = header;
        if (generation != location >> 32 or key_len != key.len) return null;
        const size = recordWords(key_len, value_len) orelse return null;
        if (size > end - at) return null;

        var crc: Crc32c = .init();
        crc.update(std.mem.sliceAsBytes(header[1..]));
        const key_words = wordsFor(key.len);
        const body = self.words[at + HEADER_WORDS ..][0 .. size - HEADER_WORDS];
        for (body[0..key_words], 0..) |*from, index| {
            const word = @atomicLoad(u32, from, .acquire);
            if (word != wordAt(key, index)) return null;
            crc.update(std.mem.asBytes(&word));
        }
        for (body[key_words..], 0..) |*from, index| {
            const word = @atomicLoad(u32, from, .acquire);
            crc.update(std.mem.asBytes(&word));
            const start = index * WORD_BYTES;
            const count = @min(WORD_BYTES, value_len - start);
            if (value_len <= buffer.len) @memcpy(buffer[start..][0..count], std.mem.asBytes(&word)[0..count]);
        }
        if (crc.final() != wanted_crc) return null;
        // INVARIANT: every load above acquires. One that saw a word of a later record also sees
        // the generation that was stored before it, so this finds a segment recycled meanwhile.
        if (self.generations[segment].load(.acquire) != generation) return null;
        return if (value_len <= buffer.len) buffer[0..value_len] else error.NoSpaceLeft;
    }

    fn putTagged(self: *HintCache, tag: u64, key: []const u8, value: []const u8) Put {
        const size = recordWords(key.len, value.len) orelse return .too_large;
        if (size > self.segment_words) return .too_large;
        if (self.is_writing.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return .busy;
        defer self.is_writing.store(false, .release);
        defer self.assertInvariants();

        if (size > self.segment_words - self.used) self.recycleNext();
        const at = self.active * self.segment_words + self.used;
        const generation = self.generations[self.active].load(.monotonic);
        var header = [HEADER_WORDS]u32{ 0, generation, @intCast(key.len), @intCast(value.len) };
        var crc: Crc32c = .init();
        crc.update(std.mem.sliceAsBytes(header[1..]));
        var to = at + HEADER_WORDS;
        for ([_][]const u8{ key, value }) |bytes| for (0..wordsFor(bytes.len)) |index| {
            const word = wordAt(bytes, index);
            crc.update(std.mem.asBytes(&word));
            @atomicStore(u32, &self.words[to], word, .release);
            to += 1;
        };
        header[0] = crc.final();
        for (header, self.words[at..][0..HEADER_WORDS]) |word, *word_to| @atomicStore(u32, word_to, word, .release);
        self.used += size;

        const slot = self.slotFor(tag);
        slot.tag.store(tag, .release);
        slot.location.store(@as(u64, generation) << 32 | at, .release);
        return .stored;
    }

    /// Gives up every record of the oldest segment, which is filled next.
    fn recycleNext(self: *HintCache) void {
        self.active = (self.active + 1) % self.generations.len;
        self.used = 0;
        const next = self.generations[self.active].load(.monotonic) +% 1;
        if (next == 0) self.forgetActive();
        self.generations[self.active].store(if (next == 0) 1 else next, .release);
    }

    /// Clears the active segment and every slot that leads into it, since records of its
    /// first generations would count again once the numbers start over.
    fn forgetActive(self: *HintCache) void {
        for (self.buckets) |*bucket| for (&bucket.slots) |*slot| {
            const at: u32 = @truncate(slot.location.load(.monotonic));
            if (at / self.segment_words == self.active) slot.location.store(0, .release);
        };
        // INVARIANT: a reader can still hold a location from before, so the words go too.
        for (self.words[self.active * self.segment_words ..][0..self.segment_words]) |*word| @atomicStore(u32, word, 0, .release);
    }

    /// The slot of the same tag, or one that leads nowhere, or the next in turn.
    fn slotFor(self: *HintCache, tag: u64) *Slot {
        const slots = &self.bucketOf(tag).slots;
        for (slots) |*slot| if (slot.tag.load(.monotonic) == tag) return slot;
        for (slots) |*slot| if (self.liveSegment(slot.location.load(.monotonic)) == null) return slot;
        self.victim = (self.victim + 1) % SLOTS_PER_BUCKET;
        return &slots[self.victim];
    }
};

fn wordsFor(len: usize) usize {
    return len / WORD_BYTES + @intFromBool(len % WORD_BYTES != 0);
}

/// Null when the lengths do not fit in a header.
fn recordWords(key_len: usize, value_len: usize) ?usize {
    const max = std.math.maxInt(u32) / 4;
    if (key_len > max or value_len > max) return null;
    return HEADER_WORDS + wordsFor(key_len) + wordsFor(value_len);
}

/// Four bytes of `bytes`, with zeros after its end.
fn wordAt(bytes: []const u8, index: usize) u32 {
    var word: [WORD_BYTES]u8 = @splat(0);
    const rest = bytes[index * WORD_BYTES ..];
    const count = @min(rest.len, WORD_BYTES);
    @memcpy(word[0..count], rest[0..count]);
    return @bitCast(word);
}

const testing = std.testing;

fn expectValue(cache: *const HintCache, key: []const u8, wanted: ?[]const u8) !void {
    var buffer: [256]u8 = undefined;
    const value = try cache.get(key, &buffer);
    errdefer std.debug.print("key {s}\n", .{key});
    if (wanted) |text| try testing.expectEqualStrings(text, value orelse return error.Missing) else try testing.expectEqual(null, value);
}

test "a value is found by its whole key, and the newest one wins" {
    var cache: HintCache = try .init(testing.allocator, .{});
    defer cache.deinit(testing.allocator);
    try expectValue(&cache, "a", null);
    for ([_][2][]const u8{ .{ "a", "one" }, .{ "ab", "" }, .{ "", "empty key" }, .{ "a\x00", "zero" }, .{ "a", "newest" } }) |entry| {
        try testing.expectEqual(.stored, cache.put(entry[0], entry[1]));
        try expectValue(&cache, entry[0], entry[1]);
    }
    try expectValue(&cache, "a", "newest");
    try expectValue(&cache, "ab", "");
    try expectValue(&cache, "a\x00", "zero");
    try expectValue(&cache, "abc", null);

    var small: [5]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, cache.get("a", &small));
    var exact: [6]u8 = undefined;
    try testing.expectEqualStrings("newest", (try cache.get("a", &exact)).?);
}

test "another key with the same hash is a miss" {
    var cache: HintCache = try .init(testing.allocator, .{ .buckets = 1 });
    defer cache.deinit(testing.allocator);
    var buffer: [16]u8 = undefined;
    try testing.expectEqual(.stored, cache.putTagged(7, "lane-a", "A"));
    try testing.expectEqualStrings("A", (try cache.getTagged(7, "lane-a", &buffer)).?);
    try testing.expectEqual(null, try cache.getTagged(7, "lane-b", &buffer));
    try testing.expectEqual(null, try cache.getTagged(7, "lane-ab", &buffer));
    try testing.expectEqual(.stored, cache.putTagged(7, "lane-b", "B"));
    try testing.expectEqualStrings("B", (try cache.getTagged(7, "lane-b", &buffer)).?);
    try testing.expectEqual(null, try cache.getTagged(7, "lane-a", &buffer));
}

test "a record with any changed bit is a miss" {
    var cache: HintCache = try .init(testing.allocator, .{});
    defer cache.deinit(testing.allocator);
    try testing.expectEqual(.stored, cache.put("key", "value"));
    for (cache.words[0..cache.used]) |*word| for (0..32) |bit| {
        const mask = @as(u32, 1) << @intCast(bit);
        word.* ^= mask;
        try expectValue(&cache, "key", null);
        word.* ^= mask;
    };
    try expectValue(&cache, "key", "value");
}

test "a full cache gives up its oldest segment as a whole" {
    // INVARIANT: A record has six words here, so a segment has room for two.
    var cache: HintCache = try .init(testing.allocator, .{ .buckets = 16, .segments = 3, .segment_bytes = 12 * WORD_BYTES });
    defer cache.deinit(testing.allocator);
    const keys = [_][]const u8{ "k0", "k1", "k2", "k3", "k4", "k5", "k6" };
    for (keys[0..6]) |key| try testing.expectEqual(.stored, cache.put(key, key));
    for (keys[0..6]) |key| try expectValue(&cache, key, key);
    try testing.expectEqual(.stored, cache.put(keys[6], keys[6]));
    for (keys[0..2]) |key| try expectValue(&cache, key, null);
    for (keys[2..]) |key| try expectValue(&cache, key, key);

    try testing.expectEqual(.too_large, cache.put("k7", "0123456789abcdef0123456789abcde"));
    try testing.expectEqual(.stored, cache.put("k7", "0123456789abcdef0123456789ab"));
    for (keys[2..4]) |key| try expectValue(&cache, key, null);
    for (keys[4..]) |key| try expectValue(&cache, key, key);
}

test "generation zero stays the mark of an empty slot" {
    var cache: HintCache = try .init(testing.allocator, .{ .segments = 2, .segment_bytes = 6 * WORD_BYTES });
    defer cache.deinit(testing.allocator);
    cache.generations[1].store(std.math.maxInt(u32), .monotonic);
    for ([_][]const u8{ "a", "b" }) |key| try testing.expectEqual(.stored, cache.put(key, key));
    try testing.expectEqual(1, cache.generations[1].load(.monotonic));
    try expectValue(&cache, "b", "b");
}

test "a record given up long ago stays gone when the generations start again" {
    // INVARIANT: A record has six words here, so a segment has room for two.
    var cache: HintCache = try .init(testing.allocator, .{ .buckets = 16, .segments = 2, .segment_bytes = 12 * WORD_BYTES });
    defer cache.deinit(testing.allocator);
    for ([_][]const u8{ "a", "b", "c", "d" }) |key| try testing.expectEqual(.stored, cache.put(key, key));
    const stale = for (&cache.bucketOf(HintCache.tagOf("b")).slots) |*slot| {
        if (slot.tag.load(.monotonic) == HintCache.tagOf("b")) break slot.location.load(.monotonic);
    } else return error.Missing;
    try testing.expectEqual(1, stale >> 32);
    cache.generations[0].store(std.math.maxInt(u32), .monotonic);
    try expectValue(&cache, "b", null);

    try testing.expectEqual(.stored, cache.put("e", "e"));
    try testing.expectEqual(1, cache.generations[0].load(.monotonic));
    try expectValue(&cache, "a", null);
    try expectValue(&cache, "b", null);
    for ([_][]const u8{ "c", "d", "e" }) |key| try expectValue(&cache, key, key);
    for (cache.buckets) |*bucket| for (&bucket.slots) |*slot| try testing.expect(slot.location.load(.monotonic) != stale);
    var buffer: [16]u8 = undefined;
    try testing.expectEqual(null, try cache.read(stale, "b", &buffer));
}

test "a second writer does not wait, and readers do not care" {
    var cache: HintCache = try .init(testing.allocator, .{});
    defer cache.deinit(testing.allocator);
    try testing.expectEqual(.stored, cache.put("a", "1"));
    cache.is_writing.store(true, .monotonic);
    try testing.expectEqual(.busy, cache.put("a", "2"));
    try expectValue(&cache, "a", "1");
    cache.is_writing.store(false, .monotonic);
    try testing.expectEqual(.stored, cache.put("a", "2"));
    try expectValue(&cache, "a", "2");
}

test "sizes that the index cannot hold are refused" {
    for ([_]Options{ .{ .buckets = 0 }, .{ .buckets = 3 }, .{ .segments = 1 }, .{ .segment_bytes = 16 }, .{ .segment_bytes = 1022 }, .{ .segments = MAX_SEGMENTS, .segment_bytes = 1 << 20 } }) |options| {
        try testing.expectError(error.InvalidOptions, HintCache.init(testing.allocator, options));
    }
}

test "readers never see a wrong value while segments are recycled" {
    const Shared = struct {
        cache: HintCache,
        is_done: Atomic(bool) = .init(false),
        wrong: Atomic(u32) = .init(0),

        /// Repeats the number of the key, so a value of another key or a torn one shows.
        fn valueOf(number: u32) [32]u8 {
            const words: [8]u32 = @splat(number *% 0x9E3779B1);
            return @bitCast(words);
        }

        fn readAll(shared: *@This()) void {
            var buffer: [64]u8 = undefined;
            var number: u32 = 0;
            while (!shared.is_done.load(.acquire)) : (number = (number + 1) % 64) {
                const value = shared.cache.get(std.mem.asBytes(&number), &buffer) catch null orelse continue;
                if (!std.mem.eql(u8, value, &valueOf(number))) _ = shared.wrong.fetchAdd(1, .monotonic);
            }
        }
    };
    var shared: Shared = .{ .cache = try .init(testing.allocator, .{ .buckets = 16, .segments = 2, .segment_bytes = 256 }) };
    defer shared.cache.deinit(testing.allocator);
    var threads: [3]std.Thread = undefined;
    var started: usize = 0;
    {
        defer for (threads[0..started]) |thread| thread.join();
        defer shared.is_done.store(true, .release);
        for (&threads) |*thread| {
            thread.* = try .spawn(.{}, Shared.readAll, .{&shared});
            started += 1;
        }
        for (0..100_000) |i| {
            const number: u32 = @intCast(i % 64);
            try testing.expectEqual(.stored, shared.cache.put(std.mem.asBytes(&number), &Shared.valueOf(number)));
        }
    }
    try testing.expectEqual(0, shared.wrong.load(.monotonic));
}
