// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Multi-core parsing of a file of any size, in bounded memory, in one pass.
//!
//! `parallel.parseReader` loads a known-size input (<= 1 GiB) and parses it on every core;
//! anything larger streams on one core. Here each worker instead reads its own byte range
//! of the file through its own window (`readPositional`, no shared seek position) and
//! parses it with `stream.streamReader`. Memory = the windows, whatever the file size.
//!
//! Ranges start at a record start found by *speculating* that the cut is outside quotes
//! (the first terminator after it). That speculation is checked for free: the strict
//! paths reject a range that ends inside a quote (`UnterminatedQuote`) or misplaces one
//! (`InvalidQuote`), so if every range parses, every range held an even number of quotes,
//! every cut really was outside quotes, and the output equals the serial parse. If any
//! range fails, every sink is reset (`onReset`) and the file is parsed serially by the
//! exact path, so the result (and any error) is the serial one. (DuckDB also guesses a
//! start and checks it; this check is exact because the strict parser does it.)
//!
//! Window size is the tuning knob: a window that fits the core's L2 is parsed while the
//! bytes the read just wrote are still in that cache (provenance lab, zig/exp05: 512 KiB-1 MiB fastest with a 1.25 MiB L2; 32 MiB 33% slower).

const std = @import("std");
const types = @import("types.zig");
const stream = @import("stream.zig");
const parallel = @import("parallel.zig");

const Options = types.Options;

/// A `std.Io.Reader` over bytes `[pos, end)` of a file, read positionally straight into
/// the reader's own buffer (no second copy, no shared file position: one per worker).
pub const RangeReader = struct {
    file: std.Io.File,
    io: std.Io,
    pos: u64,
    end: u64,
    failure: ?std.Io.File.ReadPositionalError = null,
    interface: std.Io.Reader,

    pub fn init(io: std.Io, file: std.Io.File, start: u64, end: u64, window: []u8) RangeReader {
        return .{ .file = file, .io = io, .pos = start, .end = end, .interface = .{
            .vtable = &.{ .stream = streamFn },
            .buffer = window,
            .seek = 0,
            .end = 0,
        } };
    }

    fn streamFn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *RangeReader = @fieldParentPtr("interface", r);
        if (self.pos >= self.end) return error.EndOfStream;
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const left = self.end - self.pos;
        const want: usize = if (left < dest.len) @intCast(left) else dest.len; // zsnag:ok left < dest.len
        const n = self.file.readPositional(self.io, &.{dest[0..want]}, self.pos) catch |e| {
            self.failure = e;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        self.pos += n;
        w.advance(n);
        return n;
    }
};

/// `serial`: one worker was given; `serial_fallback`: a range failed, so the file was
/// re-parsed serially (the result and any error are the serial ones).
pub const Mode = enum { parallel, serial, serial_fallback };

pub const FileError = stream.StreamError || std.Io.Cancelable || error{BadWorkerCount};

/// Push every field of the file (`size` bytes) to `onField(ctxs[i], …)` on `ctxs.len`
/// workers. `files[i]` is worker i's handle to it: open one per worker (the same handle
/// repeated works, but Windows serializes I/O on one synchronous handle; measured with
/// 8 workers, provenance lab, rust/exp03: 226 ms shared vs 150 ms one handle each).
/// `windows[i]` is worker i's read window (larger than the longest record) and
/// `scratches[i]` its unescape buffer (>= the longest field). Concatenating the sinks in
/// index order gives the serial field sequence. `onReset(ctx)` must clear a sink: it is
/// called on every sink before the serial fallback (which feeds `ctxs[0]` only).
pub fn forEachFieldFile(
    io: std.Io,
    files: []const std.Io.File,
    size: u64,
    opts: Options,
    windows: []const []u8,
    scratches: []const []u8,
    ctxs: anytype,
    comptime onField: fn (std.meta.Elem(@TypeOf(ctxs)), bytes: []const u8, last_in_record: bool) void,
    comptime onReset: fn (std.meta.Elem(@TypeOf(ctxs))) void,
) FileError!Mode {
    try opts.validate();
    const n = ctxs.len;
    if (n == 0 or n > parallel.max_workers or files.len != n or windows.len != n or scratches.len != n) return error.BadWorkerCount;
    const Ctx = std.meta.Elem(@TypeOf(ctxs));
    const Task = struct {
        fn parse(out: *?stream.StreamError, io_: std.Io, f: std.Io.File, a: u64, b: u64, win: []u8, scr: []u8, o: Options, ctx: Ctx) void {
            var rr = RangeReader.init(io_, f, a, b, win);
            stream.streamReader(&rr.interface, scr, o, ctx, onField) catch |e| {
                out.* = e;
            };
        }
    };

    if (n > 1) {
        // Speculative record starts: the first terminator after each raw cut, assuming
        // the cut is outside quotes (checked by the range parses, see the file comment).
        var bounds: [parallel.max_workers + 1]u64 = undefined;
        bounds[0] = 0;
        bounds[n] = size;
        var ok = true;
        for (1..n) |i| {
            const cut: u64 = @intCast(@as(u128, size) * i / n); // zsnag:ok < size
            const start = try startAfter(io, files[0], size, cut, windows[0], opts) orelse {
                ok = false; // no terminator within a window of the cut: go serial
                break;
            };
            bounds[i] = @max(start, bounds[i - 1]);
        }
        if (ok) {
            var errs: [parallel.max_workers]?stream.StreamError = @splat(null);
            {
                var g: std.Io.Group = .init;
                for (0..n) |i| g.async(io, Task.parse, .{ &errs[i], io, files[i], bounds[i], bounds[i + 1], windows[i], scratches[i], opts, ctxs[i] });
                try g.await(io);
            }
            for (errs[0..n]) |e| if (e != null) {
                ok = false;
            };
            if (ok) return .parallel;
        }
        for (ctxs) |c| onReset(c);
    }
    // Serial, exact: the reference result and the reference error.
    var err: ?stream.StreamError = null;
    Task.parse(&err, io, files[0], 0, size, windows[0], scratches[0], opts, ctxs[0]);
    if (err) |e| return e;
    return if (n == 1) .serial else .serial_fallback;
}

/// The first record start after `cut` (past the first `\n`, `\r\n` or lone `\r`),
/// assuming `cut` is outside quotes; `size` if none before the end; null if no
/// terminator lies within `probe.len` bytes of the cut.
fn startAfter(io: std.Io, file: std.Io.File, size: u64, cut: u64, probe: []u8, opts: Options) stream.StreamError!?u64 {
    _ = opts;
    if (cut == 0) return 0;
    const from = cut - 1; // include the byte before the cut: a cut right after `\n` is a start
    var rr = RangeReader.init(io, file, from, size, probe);
    const r = &rr.interface;
    r.fillMore() catch |e| switch (e) {
        error.EndOfStream => return size,
        error.ReadFailed => return error.ReadFailed,
    };
    while (r.bufferedLen() < probe.len) r.fillMore() catch |e| switch (e) {
        error.EndOfStream => break,
        error.ReadFailed => return error.ReadFailed,
    };
    const buf = r.buffered();
    for (buf, 0..) |c, j| {
        if (c == '\n') return from + j + 1;
        if (c == '\r') {
            if (j + 1 < buf.len) return from + j + 1 + @intFromBool(buf[j + 1] == '\n');
            return null; // `\r` at the probe's end: can't tell `\r\n`; let the caller decide
        }
    }
    return if (from + buf.len >= size) size else null;
}
