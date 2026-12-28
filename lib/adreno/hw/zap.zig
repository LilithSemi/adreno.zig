//! Zap shader load through the secure world. The image is an ELF32 file with
//! a header segment, one load segment and a hash segment.

const std = @import("std");
const smc = @import("smc.zig");
const cache = @import("cache.zig");
const mmio = @import("mmio.zig");

pub const pas_id: u64 = 0xd;
pub const init_image: u64 = 0x4200_0201;
pub const mem_setup: u64 = 0x4200_0202;
pub const auth_and_reset: u64 = 0x4200_0205;

const type_mask: u32 = 7 << 24;
const type_hash: u32 = 2 << 24;
const pt_load = 1;
const align_size: u64 = 0x1000;

pub const Error = error{ NotElf, Truncated, NoHash, TooLarge, Unaligned, Rejected };

pub const Header = struct {
    kind: u32,
    offset: u32,
    paddr: u32,
    filesz: u32,
    memsz: u32,
    flags: u32,

    fn loads(self: Header) bool {
        return self.flags & type_mask != type_hash and self.kind == pt_load and self.memsz != 0;
    }
};

pub const Plan = struct {
    count: usize,
    phoff: usize,
    hash: usize,
    min_pa: u64,
    max_pa: u64,

    pub fn extent(self: Plan) u64 {
        return self.max_pa - self.min_pa;
    }
};

fn le32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

pub fn header(image: []const u8, plan_phoff: usize, index: usize) Header {
    const base = plan_phoff + index * 32;
    return .{
        .kind = le32(image, base),
        .offset = le32(image, base + 4),
        .paddr = le32(image, base + 12),
        .filesz = le32(image, base + 16),
        .memsz = le32(image, base + 20),
        .flags = le32(image, base + 24),
    };
}

pub fn plan(image: []const u8, region_size: u64) Error!Plan {
    if (image.len < 52 or !std.mem.eql(u8, image[0..4], "\x7fELF") or image[4] != 1) return error.NotElf;
    const phoff = le32(image, 28);
    const phentsize = std.mem.readInt(u16, image[42..][0..2], .little);
    const phnum = std.mem.readInt(u16, image[44..][0..2], .little);
    if (phentsize != 32 or phnum < 2 or phoff + @as(usize, phnum) * 32 > image.len) return error.NotElf;

    var result: Plan = .{ .count = phnum, .phoff = phoff, .hash = 0, .min_pa = std.math.maxInt(u64), .max_pa = 0 };
    for (0..phnum) |index| {
        const ph = header(image, phoff, index);
        if (@as(u64, ph.offset) + ph.filesz > image.len) return error.Truncated;
        if (ph.flags & type_mask == type_hash) {
            if (result.hash == 0 and index > 0) result.hash = index;
            continue;
        }
        if (!ph.loads()) continue;
        result.min_pa = @min(result.min_pa, ph.paddr);
        result.max_pa = @max(result.max_pa, std.mem.alignForward(u64, @as(u64, ph.paddr) + ph.memsz, align_size));
    }
    if (result.hash == 0 or result.max_pa == 0 or result.extent() > region_size) return error.NoHash;
    for (0..phnum) |index| {
        const ph = header(image, phoff, index);
        if (ph.loads() and (ph.paddr - result.min_pa) & 3 != 0) return error.Unaligned;
    }
    return result;
}

/// Bytes of the metadata buffer: the ELF and program headers, then the hash segment.
pub fn metadataSize(image: []const u8, p: Plan) usize {
    return header(image, p.phoff, 0).filesz + header(image, p.phoff, p.hash).filesz;
}

pub fn writeMetadata(image: []const u8, p: Plan, buffer: []u8) void {
    const first = header(image, p.phoff, 0);
    const hash = header(image, p.phoff, p.hash);
    @memcpy(buffer[0..first.filesz], image[first.offset..][0..first.filesz]);
    @memcpy(buffer[first.filesz..][0..hash.filesz], image[hash.offset..][0..hash.filesz]);
}

/// Copies the load segments into the carve-out with aligned 32 bit stores.
pub fn loadSegments(image: []const u8, p: Plan, region: usize) void {
    for (0..p.count) |index| {
        const ph = header(image, p.phoff, index);
        if (!ph.loads()) continue;
        const destination = region + (ph.paddr - p.min_pa);
        var offset: usize = 0;
        while (offset < ph.memsz) : (offset += 4) {
            var bytes: [4]u8 = @splat(0);
            if (offset < ph.filesz) {
                const chunk = image[ph.offset + offset ..][0..@min(4, ph.filesz - offset)];
                @memcpy(bytes[0..chunk.len], chunk);
            }
            mmio.write32(destination + offset, std.mem.readInt(u32, &bytes, .little));
        }
    }
}

pub const Step = enum { init_image, mem_setup, auth_and_reset };

pub const Failure = struct { step: Step, status: i64, resumes: u32 };

pub var last_failure: ?Failure = null;

/// First two calls. The metadata buffer must be physically contiguous.
pub fn prepare(metadata_physical: u64, metadata_length: usize, region_physical: u64, p: Plan) Error!void {
    cache.cleanRange(@intCast(metadata_physical), metadata_length);
    const init = smc.callResuming(.{ init_image, 0x82, pas_id, metadata_physical, 0, 0, 0 });
    if (init.status != 0) {
        last_failure = .{ .step = .init_image, .status = init.status, .resumes = init.resumes };
        return error.Rejected;
    }
    const setup = smc.callResuming(.{ mem_setup, 0x3, pas_id, region_physical, p.extent(), 0, 0 });
    if (setup.status != 0) {
        last_failure = .{ .step = .mem_setup, .status = setup.status, .resumes = setup.resumes };
        return error.Rejected;
    }
}

pub fn authenticate() Error!u32 {
    const auth = smc.callResuming(.{ auth_and_reset, 0x1, pas_id, 0, 0, 0, 0 });
    if (auth.status != 0) {
        last_failure = .{ .step = .auth_and_reset, .status = auth.status, .resumes = auth.resumes };
        return error.Rejected;
    }
    return auth.resumes;
}

test "plan finds the load range and the hash segment" {
    var image: [0x60 + 3 * 32]u8 = @splat(0);
    @memcpy(image[0..4], "\x7fELF");
    image[4] = 1;
    std.mem.writeInt(u32, image[28..][0..4], 0x34, .little);
    std.mem.writeInt(u16, image[42..][0..2], 32, .little);
    std.mem.writeInt(u16, image[44..][0..2], 3, .little);
    const second = 0x34 + 32;
    std.mem.writeInt(u32, image[second..][0..4], 1, .little);
    std.mem.writeInt(u32, image[second + 12 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, image[second + 20 ..][0..4], 0x430, .little);
    std.mem.writeInt(u32, image[second + 24 ..][0..4], 0x0800_0007, .little);
    const third = 0x34 + 64;
    std.mem.writeInt(u32, image[third + 24 ..][0..4], 0x0200_0000, .little);
    const result = try plan(&image, 0x1000);
    try std.testing.expectEqual(@as(usize, 2), result.hash);
    try std.testing.expectEqual(@as(u64, 0x1000), result.extent());
}
