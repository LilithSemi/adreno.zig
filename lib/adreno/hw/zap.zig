//! Zap shader load through the secure world. The image is an ELF32 file with
//! a header segment, one load segment and a hash segment.

const std = @import("std");
const elf = std.elf;
const smc = @import("smc.zig");
const cache = @import("cache.zig");
const mmio = @import("mmio.zig");

comptime {
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

pub const pas_id: u64 = 0xd;
pub const init_image: u64 = 0x4200_0201;
pub const mem_setup: u64 = 0x4200_0202;
pub const auth_and_reset: u64 = 0x4200_0205;

const Ehdr = elf.Elf32.Ehdr;
const Phdr = elf.Elf32.Phdr;

const type_mask: u32 = 7 << 24;
const type_hash: u32 = 2 << 24;
const align_size: u64 = 0x1000;

pub const Error = error{ NotElf, Truncated, NoHash, TooLarge, Unaligned, Rejected };

fn isHash(ph: Phdr) bool {
    return @as(u32, @bitCast(ph.flags)) & type_mask == type_hash;
}

fn loads(ph: Phdr) bool {
    return !isHash(ph) and ph.type == .LOAD and ph.memsz != 0;
}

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

pub fn header(image: []const u8, phoff: usize, index: usize) Phdr {
    return std.mem.bytesToValue(Phdr, image[phoff + index * @sizeOf(Phdr) ..][0..@sizeOf(Phdr)]);
}

pub fn plan(image: []const u8, region_size: u64) Error!Plan {
    if (image.len < @sizeOf(Ehdr)) return error.NotElf;
    const ehdr = std.mem.bytesToValue(Ehdr, image[0..@sizeOf(Ehdr)]);
    if (!std.mem.eql(u8, &ehdr.ident.magic, elf.MAGIC) or ehdr.ident.class != .@"32" or ehdr.ident.data != .@"2LSB") return error.NotElf;
    const phoff = ehdr.phoff;
    const phnum = ehdr.phnum;
    if (ehdr.phentsize != @sizeOf(Phdr) or phnum < 2 or phoff + @as(usize, phnum) * @sizeOf(Phdr) > image.len) return error.NotElf;

    var result: Plan = .{ .count = phnum, .phoff = phoff, .hash = 0, .min_pa = std.math.maxInt(u64), .max_pa = 0 };
    for (0..phnum) |index| {
        const ph = header(image, phoff, index);
        if (@as(u64, ph.offset) + ph.filesz > image.len) return error.Truncated;
        if (isHash(ph)) {
            if (result.hash == 0 and index > 0) result.hash = index;
            continue;
        }
        if (!loads(ph)) continue;
        result.min_pa = @min(result.min_pa, ph.paddr);
        result.max_pa = @max(result.max_pa, std.mem.alignForward(u64, @as(u64, ph.paddr) + ph.memsz, align_size));
    }
    if (result.hash == 0 or result.max_pa == 0 or result.extent() > region_size) return error.NoHash;
    for (0..phnum) |index| {
        const ph = header(image, phoff, index);
        if (loads(ph) and (ph.paddr - result.min_pa) & 3 != 0) return error.Unaligned;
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
        if (!loads(ph)) continue;
        const destination = region + (ph.paddr - p.min_pa);
        var offset: usize = 0;
        while (offset < ph.memsz) : (offset += 4) {
            var bytes: [4]u8 = @splat(0);
            if (offset < ph.filesz) {
                const chunk = image[ph.offset + offset ..][0..@min(4, ph.filesz - offset)];
                @memcpy(bytes[0..chunk.len], chunk);
            }
            mmio.write(u32, destination + offset, std.mem.readInt(u32, &bytes, .little));
        }
    }
}

/// First two calls. The metadata buffer must be physically contiguous.
pub fn prepare(monitor: *smc.Monitor, metadata_physical: u64, metadata_length: usize, region_physical: u64, p: Plan) Error!void {
    cache.cleanRange(@intCast(metadata_physical), metadata_length);
    const init = monitor.callResuming(.{ init_image, 0x82, pas_id, metadata_physical, 0, 0, 0 });
    if (init.status != 0) return error.Rejected;
    const setup = monitor.callResuming(.{ mem_setup, 0x3, pas_id, region_physical, p.extent(), 0, 0 });
    if (setup.status != 0) return error.Rejected;
}

pub fn authenticate(monitor: *smc.Monitor) Error!u32 {
    const auth = monitor.callResuming(.{ auth_and_reset, 0x1, pas_id, 0, 0, 0, 0 });
    if (auth.status != 0) return error.Rejected;
    return auth.resumes;
}

test "plan finds the load range and the hash segment" {
    var image: [@sizeOf(Ehdr) + 3 * @sizeOf(Phdr)]u8 = @splat(0);
    const ehdr: Ehdr = .{
        .ident = .{ .class = .@"32", .data = .@"2LSB", .version = 1, .osabi = .NONE, .abiversion = 0 },
        .type = .EXEC,
        .machine = .NONE,
        .version = 1,
        .entry = 0,
        .phoff = @sizeOf(Ehdr),
        .shoff = 0,
        .flags = .{ .int = 0 },
        .ehsize = @sizeOf(Ehdr),
        .phentsize = @sizeOf(Phdr),
        .phnum = 3,
        .shentsize = 0,
        .shnum = 0,
        .shstrndx = 0,
    };
    const load: Phdr = .{ .type = .LOAD, .offset = 0, .vaddr = 0, .paddr = 0x1000, .filesz = 0, .memsz = 0x430, .flags = @bitCast(@as(u32, 0x0800_0007)), .@"align" = 0x1000 };
    const hash: Phdr = .{ .type = .NULL, .offset = 0, .vaddr = 0, .paddr = 0, .filesz = 0, .memsz = 0, .flags = @bitCast(@as(u32, 0x0200_0000)), .@"align" = 0 };
    const first: Phdr = .{ .type = .NULL, .offset = 0, .vaddr = 0, .paddr = 0, .filesz = 0, .memsz = 0, .flags = .{}, .@"align" = 0 };
    @memcpy(image[0..@sizeOf(Ehdr)], std.mem.asBytes(&ehdr));
    @memcpy(image[@sizeOf(Ehdr)..][0..@sizeOf(Phdr)], std.mem.asBytes(&first));
    @memcpy(image[@sizeOf(Ehdr) + @sizeOf(Phdr) ..][0..@sizeOf(Phdr)], std.mem.asBytes(&load));
    @memcpy(image[@sizeOf(Ehdr) + 2 * @sizeOf(Phdr) ..][0..@sizeOf(Phdr)], std.mem.asBytes(&hash));
    const result = try plan(&image, 0x1000);
    try std.testing.expectEqual(@as(usize, 2), result.hash);
    try std.testing.expectEqual(@as(u64, 0x1000), result.extent());
}
