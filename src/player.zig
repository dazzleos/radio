//! Plays a station: one thread takes its stream from the network (taking
//! out the titles that come in it), another decodes it (MP3, or AAC in
//! ADTS frames) and plays it, through the sound manager. A couple of
//! seconds of the stream are kept ahead, so that the network's hiccups are
//! not heard; if it runs out, it waits for that much again.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const audio = @import("audio");
const net = @import("net.zig");

const mp3 = audio.mp3;
const aac = audio.aac;

pub const Codec = enum {
    mp3,
    aac,
};

pub const Status = enum {
    stopped,
    /// Connecting, and then waiting for enough of the stream to start.
    connecting,
    /// It ran out: waiting for enough again.
    buffering,
    playing,
    failed,
};

/// What the window shows of what is playing.
pub const Info = struct {
    status: Status = .stopped,
    /// What is on now, as the station says (its last "StreamTitle").
    title_buf: [256]u8 = undefined,
    title_len: usize = 0,
    /// Why it failed.
    failure: []const u8 = "",

    pub fn title(i: *const Info) []const u8 {
        return i.title_buf[0..i.title_len];
    }
};

pub const Player = struct {
    gpa: std.mem.Allocator,
    session: ?*Session = null,
    /// Where to write what is played instead of the sound manager (raw
    /// stereo 16 bit samples): for trying it out on Linux.
    pcm_path: ?[:0]const u8 = null,
    /// Written to when what `info` says changes (see `fd`).
    wake: linux.fd_t,

    pub fn init(gpa: std.mem.Allocator) !Player {
        const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(rc) != .SUCCESS) return error.NoEventFd;
        return .{ .gpa = gpa, .wake = @intCast(rc) };
    }

    pub fn deinit(p: *Player) void {
        p.stop();
        sys.close(p.wake);
    }

    /// Readable when what is playing has changed: `changed` reads it.
    pub fn fd(p: *const Player) linux.fd_t {
        return p.wake;
    }

    /// Whether what is playing has changed since it was last asked.
    pub fn changed(p: *Player) bool {
        var v: u64 = 0;
        return linux.errno(linux.read(p.wake, std.mem.asBytes(&v), 8)) == .SUCCESS;
    }

    /// Plays the stream at `url` (whose bit rate, if known, is `kbps`),
    /// stopping what was playing.
    pub fn play(p: *Player, url: []const u8, kbps: u32) void {
        p.stop();
        const s = Session.begin(p.gpa, url, kbps, p.wake, p.pcm_path) catch |err| {
            sys.print(sys.log_error ++ "radio: cannot play ({s})\n", .{@errorName(err)});
            return;
        };
        p.session = s;
    }

    pub fn stop(p: *Player) void {
        if (p.session) |s| s.stop();
        p.session = null;
        notify(p.wake);
    }

    /// What is playing now.
    pub fn info(p: *const Player) Info {
        const s = p.session orelse return .{};
        s.mutex.lock();
        defer s.mutex.unlock();
        return s.info;
    }
};

fn notify(fd: linux.fd_t) void {
    const one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one), 8);
}

/// A station being played: its two threads', and the window's, each
/// holding it until they are done with it.
const Session = struct {
    gpa: std.mem.Allocator,
    url: []u8,
    pcm_path: ?[:0]const u8,
    wake: linux.fd_t,
    refs: std.atomic.Value(u32) = .init(3),
    stopped: std.atomic.Value(bool) = .init(false),

    mutex: Lock = .{},
    /// The stream not yet decoded, `buf[start..end]` (moved back to the
    /// start when there is no room after it).
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    /// Set by the network's thread: what the stream is (once its headers
    /// have come), and that no more will come.
    codec: ?Codec = null,
    ended: bool = false,
    info: Info = .{ .status = .connecting },
    /// How much of the stream there is to be before playing starts.
    prebuffer: usize,

    const buf_len = 256 * 1024;

    fn begin(gpa: std.mem.Allocator, url: []const u8, kbps: u32, wake: linux.fd_t, pcm_path: ?[:0]const u8) !*Session {
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        const buf = try gpa.alloc(u8, buf_len);
        errdefer gpa.free(buf);
        const url_copy = try gpa.dupe(u8, url);
        errdefer gpa.free(url_copy);
        // Two seconds (of 128 kbit/s if it is not known).
        const rate: usize = if (kbps >= 8 and kbps <= 640) kbps else 128;
        s.* = .{ .gpa = gpa, .url = url_copy, .pcm_path = pcm_path, .wake = wake, .buf = buf, .prebuffer = rate * 1000 / 8 * 2 };
        const fetching = try std.Thread.spawn(.{}, fetchMain, .{s});
        fetching.detach();
        const playing = std.Thread.spawn(.{}, playMain, .{s}) catch |err| {
            s.stop();
            s.release();
            return err;
        };
        playing.detach();
        return s;
    }

    /// Stops it (the window's hold): its threads end soon after.
    fn stop(s: *Session) void {
        s.stopped.store(true, .release);
        s.release();
    }

    fn release(s: *Session) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        s.gpa.free(s.buf);
        s.gpa.free(s.url);
        s.gpa.destroy(s);
    }

    fn isStopped(s: *Session) bool {
        return s.stopped.load(.acquire);
    }

    /// Sets the status (with the mutex held), telling the window.
    fn setStatus(s: *Session, status: Status) void {
        if (s.info.status == status) return;
        s.info.status = status;
        if (!s.isStopped()) notify(s.wake);
    }

    fn fail(s: *Session, why: []const u8) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        if (s.info.status == .failed) return;
        s.info.failure = why;
        s.setStatus(.failed);
    }

    // --- The network's thread ----------------------------------------------

    fn fetchMain(s: *Session) void {
        defer s.release();
        s.fetch() catch |err| if (!s.isStopped()) {
            sys.print(sys.log_warning ++ "radio: the stream stopped ({s})\n", .{@errorName(err)});
            s.fail(net.describe(err));
        };
        s.mutex.lock();
        s.ended = true;
        s.mutex.unlock();
    }

    fn fetch(s: *Session) !void {
        var threaded = net.threaded(s.gpa);
        defer threaded.deinit();
        const io = threaded.io();
        var client = try net.client(s.gpa, io, s.url);
        defer client.deinit();

        const uri = std.Uri.parse(s.url) catch return error.BadUrl;
        var req = try client.request(.GET, uri, .{
            .keep_alive = false,
            .headers = .{ .user_agent = .{ .override = net.user_agent } },
            // The titles of what is on, in the stream.
            .extra_headers = &.{.{ .name = "Icy-MetaData", .value = "1" }},
        });
        defer req.deinit();
        try req.sendBodiless();
        var redirect_buf: [4096]u8 = undefined;
        var res = try req.receiveHead(&redirect_buf);
        if (res.head.status != .ok) return error.HttpError;

        var codec: ?Codec = null;
        var metaint: usize = 0;
        var headers = res.head.iterateHeaders();
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                codec = codecOf(h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "icy-metaint")) {
                metaint = std.fmt.parseInt(usize, std.mem.trim(u8, h.value, " "), 10) catch 0;
            }
        }
        s.mutex.lock();
        // Not said: guessed from the stream (see `playMain`).
        s.codec = codec;
        s.mutex.unlock();

        var transfer: [16 * 1024]u8 = undefined;
        const r = res.reader(&transfer);
        var icy: Icy = .{ .interval = metaint };
        while (!s.isStopped()) {
            const got = r.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => return res.bodyErr() orelse error.ReadFailed,
            };
            var rest = got;
            while (rest.len > 0) {
                const part = icy.split(rest);
                try s.put(part.audio);
                if (part.title) |t| s.setTitle(t);
                rest = rest[part.used..];
            }
            r.toss(got.len);
        }
    }

    /// Adds `bytes` of the stream, waiting while there is no room for them.
    fn put(s: *Session, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            if (s.isStopped()) return error.Stopped;
            s.mutex.lock();
            if (s.end == s.buf.len and s.start > 0) {
                std.mem.copyForwards(u8, s.buf, s.buf[s.start..s.end]);
                s.end -= s.start;
                s.start = 0;
            }
            const n = @min(rest.len, s.buf.len - s.end);
            @memcpy(s.buf[s.end..][0..n], rest[0..n]);
            s.end += n;
            s.mutex.unlock();
            rest = rest[n..];
            // Full: what is played makes room.
            if (n == 0) sleepMs(50);
        }
    }

    fn setTitle(s: *Session, t: []const u8) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        if (std.mem.eql(u8, s.info.title(), t)) return;
        const n = utf8Prefix(t, s.info.title_buf.len);
        @memcpy(s.info.title_buf[0..n], t[0..n]);
        s.info.title_len = n;
        notify(s.wake);
    }

    // --- The thread that plays ---------------------------------------------

    fn playMain(s: *Session) void {
        defer s.release();
        var out: Output = .{ .pcm_path = s.pcm_path };
        defer out.close();
        var dec: Decoder = .none;
        var frame: [8192]u8 = undefined;
        var pcm: [mp3.max_samples][2]i16 = undefined;
        var waiting = true;
        while (!s.isStopped()) {
            // Enough of the stream to start (or start again)?
            if (waiting) {
                s.mutex.lock();
                const ready = s.end - s.start >= s.prebuffer or (s.ended and s.end > s.start);
                const over = s.ended and s.end == s.start;
                s.mutex.unlock();
                if (over) return s.fail("The station stopped sending");
                if (!ready) {
                    sleepMs(50);
                    continue;
                }
                waiting = false;
            }
            const len = s.take(&frame, &dec) orelse {
                // Ran out.
                s.mutex.lock();
                if (s.info.status == .playing) s.setStatus(.buffering);
                s.mutex.unlock();
                waiting = true;
                continue;
            };
            const decoded = dec.decode(frame[0..len], &pcm) catch continue;
            if (decoded.samples == 0) continue;
            if (!out.open(decoded.rate)) return s.fail("Sound is not working");
            s.mutex.lock();
            if (s.info.status != .failed) s.setStatus(.playing);
            s.mutex.unlock();
            if (!out.writeAll(pcm[0..decoded.samples], &s.stopped)) {
                if (!s.isStopped()) s.fail("Sound is not working");
                return;
            }
        }
    }

    /// Takes the next whole frame into `frame`, choosing the decoder by
    /// the first frame if it is not yet chosen; its length, or null if
    /// there is none yet.
    fn take(s: *Session, frame: *[8192]u8, dec: *Decoder) ?usize {
        s.mutex.lock();
        defer s.mutex.unlock();
        const bytes = s.buf[s.start..s.end];
        if (dec.* == .none) {
            const codec = s.codec orelse guess(bytes) orelse return s.skipJunk(bytes);
            dec.* = switch (codec) {
                .mp3 => .{ .mp3 = .{} },
                .aac => .{ .aac = null },
            };
        }
        const at, const len = switch (dec.*) {
            .none => unreachable,
            .mp3 => blk: {
                const at = mp3.findFrame(bytes) orelse return s.skipJunk(bytes);
                break :blk .{ at, mp3.Header.parse(bytes[at..]).?.frameLen() };
            },
            .aac => blk: {
                const at = aac.findAdts(bytes) orelse return s.skipJunk(bytes);
                break :blk .{ at, aac.Adts.parse(bytes[at..]).?.frame_len };
            },
        };
        // The next frame's header too (that it is a frame), unless the
        // stream has ended.
        if (at + len + 4 > bytes.len and !s.ended) return null;
        if (len > frame.len) {
            s.start += at + 1;
            return null;
        }
        @memcpy(frame[0..len], bytes[at..][0..len]);
        s.start += at + len;
        return len;
    }

    /// No frame in `bytes`: if there is a lot of it, it is not the start
    /// of one, and goes (all but its end, where one may be starting).
    fn skipJunk(s: *Session, bytes: []const u8) ?usize {
        if (bytes.len > 16 * 1024) s.start += bytes.len - 8;
        return null;
    }
};

/// What a Content-Type of a stream is, if it is a kind played.
pub fn codecOf(content_type: []const u8) ?Codec {
    const t = std.mem.trim(u8, content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len], " ");
    for ([_][]const u8{ "audio/mpeg", "audio/mp3", "audio/mpeg3", "audio/x-mpeg" }) |n| if (std.ascii.eqlIgnoreCase(t, n)) return .mp3;
    for ([_][]const u8{ "audio/aac", "audio/aacp", "audio/x-aac" }) |n| if (std.ascii.eqlIgnoreCase(t, n)) return .aac;
    return null;
}

/// What a stream is, from its first bytes (whichever frames come first).
fn guess(bytes: []const u8) ?Codec {
    const m = mp3.findFrame(bytes);
    const a = aac.findAdts(bytes);
    if (m != null and (a == null or m.? < a.?)) return .mp3;
    if (a != null) return .aac;
    return null;
}

const Decoder = union(enum) {
    none,
    mp3: mp3.Decoder,
    /// Made by the first frame (which says its rate and channels).
    aac: ?aac.Decoder,

    const Decoded = struct { samples: usize, rate: u32 };

    fn decode(d: *Decoder, frame: []const u8, pcm: *[mp3.max_samples][2]i16) !Decoded {
        switch (d.*) {
            .none => unreachable,
            .mp3 => |*m| {
                const n = try m.decodeFrame(frame, pcm);
                return .{ .samples = n, .rate = mp3.Header.parse(frame).?.sample_rate };
            },
            .aac => |*a| {
                const h = aac.Adts.parse(frame) orelse return error.BadFrame;
                if (a.* == null or a.*.?.config.sample_rate != h.config.sample_rate or a.*.?.config.channels != h.config.channels)
                    a.* = aac.Decoder.init(h.config);
                const n = try a.*.?.decodeFrame(frame[h.header_len..h.frame_len], pcm[0..1024]);
                return .{ .samples = n, .rate = h.config.sample_rate };
            },
        }
    }
};

/// Where what is decoded goes: the sound manager, or a file.
const Output = struct {
    stream: ?audio.Stream = null,
    file: linux.fd_t = -1,
    rate: u32 = 0,
    pcm_path: ?[:0]const u8,

    /// Opens it at `rate` (again, if the rate has changed): whether it is.
    fn open(o: *Output, rate: u32) bool {
        if (o.rate == rate and (o.stream != null or o.file >= 0)) return true;
        o.close();
        o.rate = rate;
        if (o.pcm_path) |path| {
            o.file = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }) catch return false;
            _ = linux.fchmod(o.file, 0o644);
            sys.print("radio: writing {d} Hz stereo to {s}\n", .{ rate, path });
            return true;
        }
        o.stream = audio.Stream.open(rate) orelse return false;
        return true;
    }

    fn close(o: *Output) void {
        if (o.stream) |*s| s.close();
        o.stream = null;
        if (o.file >= 0) sys.close(o.file);
        o.file = -1;
    }

    /// Writes all of `frames`, waiting for the sound manager to take them
    /// (or until `stopped`): whether they were.
    fn writeAll(o: *Output, frames: []const [2]i16, stopped: *const std.atomic.Value(bool)) bool {
        if (o.file >= 0) {
            const bytes = std.mem.sliceAsBytes(frames);
            return linux.errno(linux.write(o.file, bytes.ptr, bytes.len)) == .SUCCESS;
        }
        const s = &(o.stream orelse return false);
        var sent: usize = 0;
        while (sent < frames.len) {
            if (stopped.load(.acquire)) return true;
            if (s.fd < 0) return false;
            const n = s.write(frames[sent..]);
            sent += n;
            if (n == 0) {
                var pfd = [_]linux.pollfd{.{ .fd = s.fd, .events = linux.POLL.OUT, .revents = 0 }};
                _ = linux.poll(&pfd, 1, 100);
            }
        }
        return true;
    }
};

/// Takes the titles out of a stream: Shoutcast's "ICY" metadata, a block
/// after every `interval` bytes of sound (a length byte, times 16 bytes of
/// "StreamTitle='...';").
pub const Icy = struct {
    /// 0 if there are none.
    interval: usize,
    /// Sound bytes until the next block.
    until: usize = 0,
    /// In a block: its bytes still to come, and those come so far.
    meta_left: usize = 0,
    in_meta: bool = false,
    meta: [16 * 255]u8 = undefined,
    meta_len: usize = 0,
    started: bool = false,

    pub const Part = struct {
        /// Sound, from the start of the bytes given.
        audio: []const u8,
        /// A title that has just finished coming.
        title: ?[]const u8 = null,
        /// How many of the bytes given this is.
        used: usize,
    };

    /// The next part of `bytes`.
    pub fn split(c: *Icy, bytes: []const u8) Part {
        if (c.interval == 0) return .{ .audio = bytes, .used = bytes.len };
        if (!c.started) {
            c.until = c.interval;
            c.started = true;
        }
        if (!c.in_meta) {
            if (c.until > 0) {
                const n = @min(c.until, bytes.len);
                c.until -= n;
                return .{ .audio = bytes[0..n], .used = n };
            }
            // The block's length.
            c.meta_left = @as(usize, bytes[0]) * 16;
            c.meta_len = 0;
            c.in_meta = true;
            if (c.meta_left == 0) {
                c.in_meta = false;
                c.until = c.interval;
            }
            return .{ .audio = &.{}, .used = 1 };
        }
        const n = @min(c.meta_left, bytes.len);
        @memcpy(c.meta[c.meta_len..][0..n], bytes[0..n]);
        c.meta_len += n;
        c.meta_left -= n;
        if (c.meta_left > 0) return .{ .audio = &.{}, .used = n };
        c.in_meta = false;
        c.until = c.interval;
        return .{ .audio = &.{}, .title = streamTitle(c.meta[0..c.meta_len]), .used = n };
    }
};

/// The StreamTitle in a block of ICY metadata.
pub fn streamTitle(meta: []const u8) ?[]const u8 {
    const key = "StreamTitle='";
    const at = std.mem.indexOf(u8, meta, key) orelse return null;
    const rest = meta[at + key.len ..];
    // It ends at "';" (a title may have a ' of its own).
    const end = std.mem.indexOf(u8, rest, "';") orelse std.mem.lastIndexOfScalar(u8, rest, '\'') orelse return null;
    return std.mem.trim(u8, rest[0..end], " ");
}

/// How much of `s` (UTF-8) fits in `max` bytes without cutting a character.
fn utf8Prefix(s: []const u8, max: usize) usize {
    if (s.len <= max) return s.len;
    var n = max;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return n;
}

/// Held only for a moment (to copy a little of the stream), so it is
/// waited for by yielding.
const Lock = struct {
    m: std.atomic.Mutex = .unlocked,

    fn lock(l: *Lock) void {
        while (!l.m.tryLock()) _ = linux.sched_yield();
    }

    fn unlock(l: *Lock) void {
        l.m.unlock();
    }
};

fn sleepMs(ms: u64) void {
    const ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = linux.nanosleep(&ts, null);
}

const testing = std.testing;

test "the codec a Content-Type names" {
    try testing.expectEqual(Codec.mp3, codecOf("audio/mpeg").?);
    try testing.expectEqual(Codec.aac, codecOf("audio/aacp; charset=x").?);
    try testing.expectEqual(@as(?Codec, null), codecOf("application/ogg"));
}

test "titles are taken out of a stream" {
    const meta = "StreamTitle='It's a song - Someone';StreamUrl='';";
    const blocks = (meta.len + 15) / 16;
    var stream: [8 + 1 + 16 * 4 + 8 + 1]u8 = @splat(0);
    @memcpy(stream[0..8], "abcdefgh");
    stream[8] = blocks;
    @memcpy(stream[9..][0..meta.len], meta);
    @memcpy(stream[9 + 16 * blocks ..][0..8], "ijklmnop");
    // An empty block.
    stream[9 + 16 * blocks + 8] = 0;
    const all = stream[0 .. 9 + 16 * blocks + 9];

    // However it comes, in pieces.
    for ([_]usize{ 1, 3, 7, all.len }) |piece| {
        var icy: Icy = .{ .interval = 8 };
        var sound: std.ArrayList(u8) = .empty;
        defer sound.deinit(testing.allocator);
        var title: ?[]const u8 = null;
        var at: usize = 0;
        while (at < all.len) {
            var rest = all[at..@min(at + piece, all.len)];
            at += rest.len;
            while (rest.len > 0) {
                const p = icy.split(rest);
                try sound.appendSlice(testing.allocator, p.audio);
                if (p.title) |t| title = t;
                rest = rest[p.used..];
            }
        }
        try testing.expectEqualStrings("abcdefghijklmnop", sound.items);
        try testing.expectEqualStrings("It's a song - Someone", title.?);
    }
}

test "what a stream is, from its frames" {
    const mp3_file = @embedFile("testdata/tone.mp3");
    try testing.expectEqual(Codec.mp3, guess(mp3_file[100..]).?);
    const aac_file = @embedFile("testdata/tone.aac");
    try testing.expectEqual(Codec.aac, guess(aac_file[100..]).?);
}
