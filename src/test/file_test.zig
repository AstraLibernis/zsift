// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! `file.forEachFieldFile`: the sinks' output concatenated must equal the serial
//! in-memory parse of the same bytes, for every worker count and window size, whether
//! the speculative split held (`.parallel`) or fell back (`.serial_fallback`).

const std = @import("std");
const testing = std.testing;
const csv = @import("../csv.zig");
const gen = @import("parallel_test.zig");

const worker_alloc = std.heap.smp_allocator; // see parallel_test.zig (ThreadSanitizer note)

const Collector = struct {
    out: std.ArrayList(u8) = .empty,
    fail: bool = false,

    fn on(self: *Collector, bytes: []const u8, last: bool) void {
        const len: u32 = @intCast(bytes.len); // zsnag:ok test fields are short
        self.out.appendSlice(worker_alloc, std.mem.asBytes(&len)) catch {
            self.fail = true;
        };
        self.out.appendSlice(worker_alloc, bytes) catch {
            self.fail = true;
        };
        self.out.append(worker_alloc, @intFromBool(last)) catch {
            self.fail = true;
        };
    }
    fn reset(self: *Collector) void {
        self.out.clearRetainingCapacity();
    }
};

fn serialOf(input: []const u8) !std.ArrayList(u8) {
    var scratch: [1 << 16]u8 = undefined;
    var c = Collector{};
    try csv.simd.forEachField(input, &scratch, .{}, &c, Collector.on);
    return c.out;
}

/// Parse `name` in `dir` with `n` workers and `win`-byte windows; returns the output.
fn fileOf(io: std.Io, dir: std.Io.Dir, name: []const u8, n: usize, win: usize, mode: *csv.file.Mode) !std.ArrayList(u8) {
    const f = try dir.openFile(io, name, .{});
    defer f.close(io);
    const size = (try f.stat(io)).size;
    var cols: [8]Collector = @splat(.{});
    var ptrs: [8]*Collector = undefined;
    var wins: [8][]u8 = undefined;
    var scrs: [8][]u8 = undefined;
    var files: [8]std.Io.File = undefined;
    // Odd worker counts share one handle, even ones open one each: both must work.
    for (0..n) |i| {
        ptrs[i] = &cols[i];
        wins[i] = try testing.allocator.alloc(u8, win);
        scrs[i] = try testing.allocator.alloc(u8, win);
        files[i] = if (n % 2 == 1 or i == 0) f else try dir.openFile(io, name, .{});
    }
    defer for (0..n) |i| {
        testing.allocator.free(wins[i]);
        testing.allocator.free(scrs[i]);
        cols[i].out.deinit(worker_alloc);
        if (n % 2 == 0 and i > 0) files[i].close(io);
    };
    mode.* = try csv.file.forEachFieldFile(io, files[0..n], size, .{}, wins[0..n], scrs[0..n], ptrs[0..n], Collector.on, Collector.reset);
    var all: std.ArrayList(u8) = .empty;
    for (cols[0..n]) |*c| {
        try testing.expect(!c.fail);
        try all.appendSlice(testing.allocator, c.out.items);
    }
    return all;
}

fn expectFileMatchesSerial(io: std.Io, input: []const u8, counts: *[2]usize) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "in.csv", .data = input });
    var want = try serialOf(input);
    defer want.deinit(worker_alloc);
    for ([_]usize{ 1, 2, 3, 5, 8 }) |n| for ([_]usize{ 4096, 1 << 16 }) |win| {
        var mode: csv.file.Mode = undefined;
        var got = try fileOf(io, tmp.dir, "in.csv", n, win, &mode);
        defer got.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, want.items, got.items);
        if (mode != .serial) counts[@intFromBool(mode == .parallel)] += 1;
    };
}

test "file: output equals serial, with quoted newlines at cuts (real thread pool)" {
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var counts: [2]usize = .{ 0, 0 };
    for (500..512) |seed| {
        const input = try gen.genCsv(alloc, seed, 300);
        defer alloc.free(input);
        try expectFileMatchesSerial(io, input, &counts);
    }
    try expectFileMatchesSerial(io, "", &counts);
    try expectFileMatchesSerial(io, "only,one,record", &counts);
    try expectFileMatchesSerial(io, "a,b\r\nc,d\r\n", &counts);
    // Both outcomes (speculation held / fell back) must have happened for this to mean anything.
    try testing.expect(counts[0] > 0 and counts[1] > 0);
}

test "file: unquoted data takes the parallel path" {
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    for (0..20000) |i| try b.print(alloc, "ST{d},2025{d:0>4},TMAX,{d},,,S,\n", .{ i % 97, i % 1231, i % 400 });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "w.csv", .data = b.items });
    var want = try serialOf(b.items);
    defer want.deinit(worker_alloc);
    var mode: csv.file.Mode = undefined;
    var got = try fileOf(io, tmp.dir, "w.csv", 8, 4096, &mode);
    defer got.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, want.items, got.items);
    try testing.expectEqual(csv.file.Mode.parallel, mode);
}

test "file: a malformed file gives the serial error" {
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    for (0..3000) |i| try b.print(alloc, "r{d},x,y\n", .{i});
    try b.appendSlice(alloc, "bad,3\" pipe,z\n");
    for (0..3000) |i| try b.print(alloc, "s{d},x,y\n", .{i});
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.csv", .data = b.items });
    // The reference is serial streaming (1 worker): a stray quote opens a region that
    // never closes, so the streaming window fills with no record end (RecordTooLong).
    var mode: csv.file.Mode = undefined;
    const want: anyerror = if (fileOf(io, tmp.dir, "bad.csv", 1, 4096, &mode)) |ok| {
        var o = ok;
        o.deinit(testing.allocator);
        return error.TestExpectedError;
    } else |e| blk: {
        break :blk e;
    };
    for ([_]usize{ 2, 4, 8 }) |n| try testing.expectError(want, fileOf(io, tmp.dir, "bad.csv", n, 4096, &mode));
}
