//! Host to GMU message queues. Queue 0 carries requests, queue 1 carries
//! acknowledgements. The queues live in memory that the GMU reads without
//! the CPU caches.

const std = @import("std");
const gmu = @import("gmu.zig");
const cache = @import("cache.zig");
const timer = @import("timer.zig");

pub const Error = error{ Timeout, Rejected, Missing };

pub const Id = struct {
    pub const start: u32 = 10;
    pub const msg11: u32 = 11;
    pub const core_fw_start: u32 = 14;
    pub const gx_bw_perf_vote: u32 = 30;
    pub const bw_table: u32 = 3;
    pub const perf_table: u32 = 4;
    pub const acd_table: u32 = 7;
};

const queue_words = gmu.hfi_queue_words;
const header_read = 10;
const header_write = 11;

pub const Queue = *[queue_words]u32;

pub const Hfi = struct {
    table: *[queue_words]u32,
    request: Queue,
    reply: Queue,
    sequence: u32 = 0,

    fn header(self: *const Hfi, queue: usize) *[12]u32 {
        return self.table[6 + queue * 12 ..][0..12];
    }

    /// Writes one message to queue 0, rings the doorbell and waits for the
    /// acknowledgement in queue 1.
    pub fn send(self: *Hfi, id: u32, payload: []const u32) Error!void {
        const size: u32 = @intCast(payload.len + 1);
        const slot = std.mem.alignForward(u32, size, 4);
        const request_header = self.header(0);
        const write_index = request_header[header_write];
        const message_header = id | size << 8 | (self.sequence & 0xfff) << 20;
        self.sequence += 1;

        self.request[write_index] = message_header;
        for (payload, 0..) |value, index| self.request[(write_index + 1 + index) % queue_words] = value;
        for (size..slot) |index| self.request[(write_index + index) % queue_words] = 0xfafa_fafa;
        cache.cleanRange(@intFromPtr(self.request), @sizeOf([queue_words]u32));
        request_header[header_write] = (write_index + slot) % queue_words;
        cache.cleanRange(@intFromPtr(self.table), @sizeOf([queue_words]u32));
        gmu.write(gmu.reg.host2gmu_intr_set, 1);

        const limit = timer.deadline(500_000);
        while (gmu.read(gmu.reg.gmu2host_intr_info) & 1 == 0) {
            if (timer.expired(limit)) return error.Timeout;
        }
        gmu.write(gmu.reg.gmu2host_intr_clr, 1);
        return self.takeReply(message_header);
    }

    fn takeReply(self: *Hfi, message_header: u32) Error!void {
        const reply_header = self.header(1);
        for (0..queue_words / 4) |_| {
            cache.flushRange(@intFromPtr(self.table), @sizeOf([queue_words]u32));
            cache.flushRange(@intFromPtr(self.reply), @sizeOf([queue_words]u32));
            const read_index = reply_header[header_read];
            if (read_index == reply_header[header_write] or read_index >= queue_words) return error.Missing;
            var message: [3]u32 = undefined;
            for (&message, 0..) |*value, index| value.* = self.reply[(read_index + index) % queue_words];
            const message_size = (message[0] >> 8) & 0xff;
            reply_header[header_read] = if (message_size == 0)
                reply_header[header_write]
            else
                (read_index + std.mem.alignForward(u32, message_size, 4)) % queue_words;
            cache.cleanRange(@intFromPtr(self.table), @sizeOf([queue_words]u32));
            if ((message[0] >> 16) & 0xf == 1 and message[1] == message_header) {
                return if (message[2] == 0) {} else error.Rejected;
            }
        }
        return error.Missing;
    }
};

pub const perf_table = blk: {
    var table: [58]u32 = @splat(0);
    const head = [_]u32{
        12,         3,
        0x00000000, 0xffffffff,
        0,          0x00380201,
        0xffffffff, 300000,
        0x00400202, 0xffffffff,
        390000,     0x00800303,
        0xffffffff, 550000,
        0x00c00404, 0xffffffff,
        687000,     0x00e00505,
        0xffffffff, 744000,
        0x01000606, 0xffffffff,
        800000,     0x01400707,
        0xffffffff, 925000,
        0x01800808, 0xffffffff,
        1000000,    0x01a00909,
        0xffffffff, 1100000,
        0x01b00a0a, 0xffffffff,
        1175000,    0x01c00b0b,
        0xffffffff, 1250000,
    };
    const tail = [_]u32{ 0, 0, 0x00400202, 220000, 0x00800303, 550000 };
    @memcpy(table[0..head.len], &head);
    @memcpy(table[50..][0..tail.len], &tail);
    break :blk table;
};

pub const bw_table = blk: {
    var table: [159]u32 = @splat(0);
    const head = [_]u32{ 9, 1, 3, 0x1, 0x7 };
    @memcpy(table[0..head.len], &head);
    table[5] = 0x0005002c;
    table[11] = 0x40000000;
    table[17] = 0x60000001;
    const address = [_]u32{ 0x00050004, 0x00050000, 0x00050068 };
    @memcpy(table[23..][0..3], &address);
    const rows = [_][3]u32{
        .{ 0x40000000, 0x40000000, 0x40000000 },
        .{ 0x61fc87f2, 0x61fc87f2, 0x60000000 },
        .{ 0x62ca4b29, 0x62ca4b29, 0x60000000 },
        .{ 0x65a61698, 0x65a61698, 0x60000000 },
        .{ 0x67999e66, 0x67999e66, 0x60000000 },
        .{ 0x69f0a7c2, 0x69f0a7c2, 0x60000000 },
        .{ 0x6b942e50, 0x6b942e50, 0x60000000 },
        .{ 0x6d643590, 0x6d643590, 0x60000000 },
        .{ 0x6f58bd62, 0x6f58bd62, 0x60000008 },
    };
    for (rows, 0..) |row, index| @memcpy(table[31 + 8 * index ..][0..3], &row);
    break :blk table;
};

pub const acd_table = blk: {
    var table: [36]u32 = @splat(0);
    const head = [_]u32{
        0x00000001, 0x00000ffe, 0x00000001, 0x0000000b,
        0xc02b5ffd, 0xc0285ffd, 0xc0285ffd, 0x882e5ffd,
        0x882e5ffd, 0xa82c5ffd, 0xa82b5ffd, 0xa82b5ffd,
        0xa82a5ffd, 0xa82a5ffd, 0xa82a5ffd,
    };
    @memcpy(table[0..head.len], &head);
    break :blk table;
};

pub const msg11_a = [3]u32{ 0x0000000c, 1, 0 };
pub const msg11_b = [3]u32{ 0x00000009, 1, 0x00001680 };
pub const core_fw_start = [1]u32{0};
pub const lowest_vote = [3]u32{ 1, 1, 1 };

test "tables keep the sizes the GMU expects" {
    try std.testing.expectEqual(@as(u32, 0x00400202), perf_table[52]);
    try std.testing.expectEqual(@as(u32, 0x6f58bd62), bw_table[31 + 64]);
    try std.testing.expectEqual(@as(u32, 0x882e5ffd), acd_table[7]);
}
