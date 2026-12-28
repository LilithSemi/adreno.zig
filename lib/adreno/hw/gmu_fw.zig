//! Block parser for the GMU firmware image. The image is a list of 16 byte
//! little-endian headers. A header with a size is followed by its payload,
//! padded to four bytes.

const std = @import("std");

pub const Block = struct {
    address: u32,
    size: u32,
    kind: u32,
    value: u32,
    data: []const u8,
};

pub const Error = error{Truncated};

pub const Iterator = struct {
    image: []const u8,
    offset: usize = 0,

    pub fn next(self: *Iterator) Error!?Block {
        if (self.offset == self.image.len) return null;
        const rest = self.image[self.offset..];
        if (rest.len < 16) return error.Truncated;
        const size = std.mem.readInt(u32, rest[4..8], .little);
        const padded = std.mem.alignForward(usize, size, 4);
        if (rest.len - 16 < padded) return error.Truncated;
        self.offset += 16 + padded;
        return .{
            .address = std.mem.readInt(u32, rest[0..4], .little),
            .size = size,
            .kind = std.mem.readInt(u32, rest[8..12], .little),
            .value = std.mem.readInt(u32, rest[12..16], .little),
            .data = rest[16..][0..size],
        };
    }
};

pub fn iterate(image: []const u8) Iterator {
    return .{ .image = image };
}

test "blocks with and without payload" {
    var image: [16 + 16 + 8]u8 = undefined;
    std.mem.writeInt(u32, image[0..4], 0x4000, .little);
    std.mem.writeInt(u32, image[4..8], 0, .little);
    std.mem.writeInt(u32, image[8..12], 1, .little);
    std.mem.writeInt(u32, image[12..16], 0x1dc, .little);
    std.mem.writeInt(u32, image[16..20], 0x10, .little);
    std.mem.writeInt(u32, image[20..24], 5, .little);
    std.mem.writeInt(u32, image[24..28], 0, .little);
    std.mem.writeInt(u32, image[28..32], 0, .little);
    @memcpy(image[32..37], "abcde");
    @memset(image[37..40], 0);

    var it = iterate(&image);
    const first = (try it.next()).?;
    try std.testing.expectEqual(@as(u32, 0x4000), first.address);
    try std.testing.expectEqual(@as(usize, 0), first.data.len);
    try std.testing.expectEqual(@as(u32, 0x1dc), first.value);
    const second = (try it.next()).?;
    try std.testing.expectEqualStrings("abcde", second.data);
    try std.testing.expectEqual(@as(?Block, null), try it.next());
}

test "truncated payload" {
    var image: [16]u8 = @splat(0);
    std.mem.writeInt(u32, image[4..8], 8, .little);
    var it = iterate(&image);
    try std.testing.expectError(error.Truncated, it.next());
}
