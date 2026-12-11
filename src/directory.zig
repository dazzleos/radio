//! The stations: from radio-browser.info, a directory of internet radio
//! stations that anyone can add to and use, free (see
//! https://api.radio-browser.info). Lists are asked for on a thread of
//! their own; only stations of kinds Radio plays (MP3 and AAC, not
//! playlists of pieces as HLS is) are kept.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const net = @import("net.zig");

/// Any of its servers (the name has them all).
const api = "https://all.api.radio-browser.info";

pub const Station = struct {
    uuid: []const u8,
    name: []const u8,
    url: []const u8,
    /// "MP3" or "AAC".
    codec: []const u8,
    kbps: u32,
    country: []const u8,
    tags: []const u8,
};

/// Which stations to list.
pub const Query = union(enum) {
    /// The most listened to.
    popular,
    /// The most listened to in a country (its ISO 3166 code).
    country: [2]u8,
    /// Those whose names have this in them.
    search: []const u8,
};

/// A list asked for, and what came.
pub const Directory = struct {
    gpa: std.mem.Allocator,
    /// Written to when a list comes (see `fd`).
    wake: linux.fd_t,
    /// The list shown, in `arena`.
    stations: []const Station = &.{},
    arena: ?*std.heap.ArenaAllocator = null,
    loading: bool = false,
    failure: []const u8 = "",
    /// What came on the thread, until `collect` takes it.
    pending: ?*Request = null,
    /// The request last made: what came for an earlier one is dropped.
    serial: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) !Directory {
        const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(rc) != .SUCCESS) return error.NoEventFd;
        return .{ .gpa = gpa, .wake = @intCast(rc) };
    }

    pub fn deinit(d: *Directory) void {
        d.freeList();
        if (@atomicRmw(?*Request, &d.pending, .Xchg, null, .acq_rel)) |r| r.destroy();
        sys.close(d.wake);
    }

    pub fn fd(d: *const Directory) linux.fd_t {
        return d.wake;
    }

    /// Asks for the stations `q` names (what is listed stays until they come).
    pub fn ask(d: *Directory, q: Query) void {
        d.serial +%= 1;
        d.loading = true;
        d.failure = "";
        const r = Request.create(d, q) catch {
            d.loading = false;
            d.failure = "Out of memory";
            return;
        };
        const t = std.Thread.spawn(.{}, Request.run, .{r}) catch {
            r.destroy();
            d.loading = false;
            d.failure = "Out of memory";
            return;
        };
        t.detach();
    }

    /// Takes a list that has come: whether one has.
    pub fn collect(d: *Directory) bool {
        var v: u64 = 0;
        _ = linux.read(d.wake, std.mem.asBytes(&v), 8);
        const r = @atomicRmw(?*Request, &d.pending, .Xchg, null, .acq_rel) orelse return false;
        if (r.serial != d.serial) {
            r.destroy();
            return false;
        }
        d.loading = false;
        if (r.failure) |f| {
            d.failure = f;
            r.destroy();
            return true;
        }
        d.freeList();
        d.arena = r.arena;
        d.stations = r.stations;
        r.arena = null;
        r.destroy();
        return true;
    }

    fn freeList(d: *Directory) void {
        if (d.arena) |a| {
            a.deinit();
            d.gpa.destroy(a);
        }
        d.arena = null;
        d.stations = &.{};
    }

    /// Tells radio-browser that a station was played (it counts them, for
    /// what is popular). Nothing is waited for.
    pub fn countPlay(d: *Directory, uuid: []const u8) void {
        const url = std.fmt.allocPrint(d.gpa, api ++ "/json/url/{s}", .{uuid}) catch return;
        const t = std.Thread.spawn(.{}, countMain, .{ d.gpa, url }) catch {
            d.gpa.free(url);
            return;
        };
        t.detach();
    }

    fn countMain(gpa: std.mem.Allocator, url: []u8) void {
        defer gpa.free(url);
        const body = net.get(gpa, url, 64 * 1024) catch return;
        gpa.free(body);
    }
};

/// A list being fetched, on its thread.
const Request = struct {
    dir: *Directory,
    gpa: std.mem.Allocator,
    url: []u8,
    serial: u32,
    arena: ?*std.heap.ArenaAllocator = null,
    stations: []const Station = &.{},
    failure: ?[]const u8 = null,

    fn create(d: *Directory, q: Query) !*Request {
        const r = try d.gpa.create(Request);
        errdefer d.gpa.destroy(r);
        r.* = .{ .dir = d, .gpa = d.gpa, .url = try urlFor(d.gpa, q), .serial = d.serial };
        return r;
    }

    fn destroy(r: *Request) void {
        if (r.arena) |a| {
            a.deinit();
            r.gpa.destroy(a);
        }
        r.gpa.free(r.url);
        r.gpa.destroy(r);
    }

    fn run(r: *Request) void {
        r.fetch() catch |err| {
            sys.print(sys.log_warning ++ "radio: no stations ({s})\n", .{@errorName(err)});
            r.failure = switch (err) {
                error.ClockNotSet => "The clock is not set yet",
                else => "The stations could not be listed: is the network connected?",
            };
        };
        // Only the last request's is kept; one before is dropped.
        if (@atomicRmw(?*Request, &r.dir.pending, .Xchg, r, .acq_rel)) |old| old.destroy();
        const one: u64 = 1;
        _ = linux.write(r.dir.wake, std.mem.asBytes(&one), 8);
    }

    fn fetch(r: *Request) !void {
        const body = try net.get(r.gpa, r.url, 4 * 1024 * 1024);
        defer r.gpa.free(body);
        const arena = try r.gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(r.gpa);
        r.arena = arena;
        r.stations = try parse(arena.allocator(), body);
    }
};

/// How many are listed (radio-browser is asked for more, as some are of
/// kinds that are not played).
const max_listed = 100;

fn urlFor(gpa: std.mem.Allocator, q: Query) ![]u8 {
    const common = "/json/stations/search?hidebroken=true&order=clickcount&reverse=true&limit=200";
    return switch (q) {
        .popular => gpa.dupe(u8, api ++ common),
        .country => |c| std.fmt.allocPrint(gpa, api ++ common ++ "&countrycode={s}", .{&c}),
        .search => |text| blk: {
            var out: std.Io.Writer.Allocating = .init(gpa);
            errdefer out.deinit();
            try out.writer.writeAll(api ++ common ++ "&name=");
            try std.Uri.Component.percentEncode(&out.writer, text, isUnreserved);
            break :blk out.toOwnedSlice();
        },
    };
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

/// The stations of kinds played in radio-browser's JSON, in its order.
pub fn parse(a: std.mem.Allocator, json: []const u8) ![]const Station {
    const Raw = struct {
        stationuuid: []const u8 = "",
        name: []const u8 = "",
        url_resolved: []const u8 = "",
        codec: []const u8 = "",
        bitrate: u32 = 0,
        countrycode: []const u8 = "",
        tags: []const u8 = "",
        hls: u8 = 0,
    };
    const raw = try std.json.parseFromSliceLeaky([]const Raw, a, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    var out: std.ArrayList(Station) = .empty;
    for (raw) |s| {
        if (out.items.len == max_listed) break;
        const played = std.mem.eql(u8, s.codec, "MP3") or std.mem.eql(u8, s.codec, "AAC");
        if (!played or s.hls != 0 or s.url_resolved.len == 0) continue;
        const name = std.mem.trim(u8, s.name, " \t\r\n");
        if (name.len == 0) continue;
        try out.append(a, .{
            .uuid = s.stationuuid,
            .name = name,
            .url = s.url_resolved,
            .codec = s.codec,
            .kbps = s.bitrate,
            .country = s.countrycode,
            .tags = s.tags,
        });
    }
    return out.items;
}

const testing = std.testing;

test "stations of kinds played are listed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const json =
        \\[{"stationuuid":"a","name":" One ","url_resolved":"http://one/","codec":"MP3","bitrate":128,"countrycode":"NZ","tags":"jazz,news","hls":0,"votes":5},
        \\ {"stationuuid":"b","name":"Two","url_resolved":"http://two/","codec":"OGG","bitrate":96,"countrycode":"","tags":"","hls":0},
        \\ {"stationuuid":"c","name":"Three","url_resolved":"http://three/","codec":"AAC","bitrate":64,"countrycode":"GB","tags":"","hls":1},
        \\ {"stationuuid":"d","name":"Four","url_resolved":"https://four/","codec":"AAC","bitrate":64,"countrycode":"GB","tags":"","hls":0}]
    ;
    const got = try parse(arena.allocator(), json);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("One", got[0].name);
    try testing.expectEqual(@as(u32, 128), got[0].kbps);
    try testing.expectEqualStrings("https://four/", got[1].url);
}

test "searches are asked for with their text encoded" {
    const url = try urlFor(testing.allocator, .{ .search = "Radio Ōtautahi & co" });
    defer testing.allocator.free(url);
    try testing.expect(std.mem.endsWith(u8, url, "&name=Radio%20%C5%8Ctautahi%20%26%20co"));
}
