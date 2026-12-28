//! Stage 1 page table for the GMU context bank. 4 KiB granule, four levels,
//! 48 bit addresses. The caller gives an arena and the physical address of
//! the arena start.

const std = @import("std");

pub const page_size = 4096;
pub const Page = [page_size]u8;

pub const attr_rw: u64 = 0xe00;
pub const attr_rw_ap1: u64 = 0xe40;

pub const Error = error{OutOfPages};

pub const Builder = struct {
    pages: []align(page_size) Page,
    physical: u64,
    used: usize = 0,
    root: u64,

    pub fn init(pages: []align(page_size) Page, physical: u64) Error!Builder {
        var builder: Builder = .{ .pages = pages, .physical = physical, .root = 0 };
        builder.root = (try builder.take()).physical;
        return builder;
    }

    const Taken = struct { physical: u64, words: *[512]u64 };

    /// Takes one zeroed page from the arena.
    pub fn take(self: *Builder) Error!Taken {
        if (self.used == self.pages.len) return error.OutOfPages;
        const page = &self.pages[self.used];
        @memset(page, 0);
        const physical = self.physical + self.used * page_size;
        self.used += 1;
        return .{ .physical = physical, .words = @ptrCast(page) };
    }

    fn tableAt(self: *Builder, physical: u64) *[512]u64 {
        const index = (physical - self.physical) / page_size;
        return @ptrCast(&self.pages[index]);
    }

    pub fn map(self: *Builder, va: u64, pa: u64, attr: u64) Error!void {
        var table = self.tableAt(self.root);
        var shift: u6 = 39;
        while (shift > 12) : (shift -= 9) {
            const slot = &table[(va >> shift) & 0x1ff];
            if (slot.* & 1 == 0) slot.* = (try self.take()).physical | 0x3;
            table = self.tableAt(slot.* & 0x0000_ffff_ffff_f000);
        }
        table[(va >> 12) & 0x1ff] = pa | attr | 0x3;
    }

    /// Maps a run of fresh zeroed pages.
    pub fn mapRun(self: *Builder, va: u64, length: usize, attr: u64) Error!void {
        const count = std.mem.alignForward(usize, length, page_size) / page_size;
        for (0..count) |index| {
            const page = try self.take();
            try self.map(va + index * page_size, page.physical, attr);
        }
    }

    /// Clears the leaf of a mapped address.
    pub fn unmap(self: *Builder, va: u64) void {
        var table = self.tableAt(self.root);
        var shift: u6 = 39;
        while (shift > 12) : (shift -= 9) {
            const slot = table[(va >> shift) & 0x1ff];
            if (slot & 1 == 0) return;
            table = self.tableAt(slot & 0x0000_ffff_ffff_f000);
        }
        table[(va >> 12) & 0x1ff] = 0;
    }

    /// The page that backs a mapped address.
    pub fn pageAt(self: *Builder, va: u64) ?*Page {
        var table = self.tableAt(self.root);
        var shift: u6 = 39;
        while (shift > 12) : (shift -= 9) {
            const slot = table[(va >> shift) & 0x1ff];
            if (slot & 1 == 0) return null;
            table = self.tableAt(slot & 0x0000_ffff_ffff_f000);
        }
        const leaf = table[(va >> 12) & 0x1ff];
        if (leaf & 1 == 0) return null;
        return &self.pages[((leaf & 0x0000_ffff_ffff_f000) - self.physical) / page_size];
    }
};

test "map and walk" {
    var pages: [16]Page align(page_size) = undefined;
    const base = @intFromPtr(&pages);
    var builder = try Builder.init(&pages, base);
    try builder.mapRun(0x6000_4000, 0x2000, attr_rw_ap1);

    var table = builder.tableAt(builder.root);
    var shift: u6 = 39;
    while (shift > 12) : (shift -= 9) {
        const slot = table[(@as(u64, 0x6000_5000) >> shift) & 0x1ff];
        try std.testing.expectEqual(@as(u64, 3), slot & 3);
        table = builder.tableAt(slot & 0x0000_ffff_ffff_f000);
    }
    const leaf = table[(@as(u64, 0x6000_5000) >> 12) & 0x1ff];
    try std.testing.expectEqual(@as(u64, @intFromPtr(builder.pageAt(0x6000_5000).?)) | 0xe43, leaf);
    try std.testing.expect(builder.pageAt(0x6000_6000) == null);
}

test "out of pages" {
    var pages: [2]Page align(page_size) = undefined;
    var builder = try Builder.init(&pages, @intFromPtr(&pages));
    try std.testing.expectError(error.OutOfPages, builder.mapRun(0x4000, 0x1000, attr_rw));
}
