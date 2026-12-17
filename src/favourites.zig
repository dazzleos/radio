//! The stations starred as favourites: kept in the user's files
//! (`path`), a line each, their listing's fields separated by tabs, so
//! they play without the directory.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const Station = @import("directory.zig").Station;

pub const path = sys.system.user_dir ++ "/.radio-favourites";

/// Most kept.
const max_size = 1 << 20;

pub const Favourites = struct {
    gpa: std.mem.Allocator,
    /// Each station's line, which its fields are in.
    lines: std.ArrayList([]u8) = .empty,
    stations: std.ArrayList(Station) = .empty,

    pub fn init(gpa: std.mem.Allocator) Favourites {
        return .{ .gpa = gpa };
    }

    pub fn deinit(f: *Favourites) void {
        for (f.lines.items) |l| f.gpa.free(l);
        f.lines.deinit(f.gpa);
        f.stations.deinit(f.gpa);
    }

    /// Those kept in `file` (none, if it cannot be read).
    pub fn load(f: *Favourites, file: [:0]const u8) void {
        const text = sys.readFileAlloc(f.gpa, file, max_size) catch return;
        defer f.gpa.free(text);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| f.addLine(line) catch return;
    }

    /// Keeps them in `file`, in place of what it had.
    pub fn save(f: *const Favourites, file: [:0]const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(f.gpa);
        for (f.lines.items) |l| {
            out.appendSlice(f.gpa, l) catch return;
            out.append(f.gpa, '\n') catch return;
        }
        var buf: [256]u8 = undefined;
        const new = std.fmt.bufPrintSentinel(&buf, "{s}.new", .{file}, 0) catch return;
        _ = linux.unlink(new);
        sys.files.writeNew(new, out.items) catch |err| {
            sys.print(sys.log_warning ++ "dazzle-radio: cannot keep the favourites: {s}\n", .{@errorName(err)});
            return;
        };
        _ = linux.rename(new, file);
    }

    /// The favourite that is `s` (by its address), if it is one.
    pub fn find(f: *const Favourites, s: Station) ?usize {
        for (f.stations.items, 0..) |have, i| if (std.mem.eql(u8, have.url, s.url)) return i;
        return null;
    }

    /// `s` made a favourite if it is not one, or not one if it is.
    pub fn toggle(f: *Favourites, s: Station) void {
        if (f.find(s)) |i| {
            f.gpa.free(f.lines.orderedRemove(i));
            _ = f.stations.orderedRemove(i);
            return;
        }
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(f.gpa);
        const fields = [_][]const u8{ s.uuid, s.name, s.url, s.codec, "", s.country, s.tags };
        for (fields, 0..) |field, i| {
            if (i > 0) line.append(f.gpa, '\t') catch return;
            if (i == 4) {
                line.print(f.gpa, "{d}", .{s.kbps}) catch return;
                continue;
            }
            // (A tab or line break in a field would end it.)
            for (field) |c| line.append(f.gpa, if (c == '\t' or c == '\n' or c == '\r') ' ' else c) catch return;
        }
        f.addLine(line.items) catch {};
    }

    fn addLine(f: *Favourites, text: []const u8) !void {
        const line = try f.gpa.dupe(u8, text);
        errdefer f.gpa.free(line);
        var fields: [7][]const u8 = undefined;
        var it = std.mem.splitScalar(u8, line, '\t');
        for (&fields) |*field| field.* = it.next() orelse return error.Malformed;
        if (it.next() != null or fields[2].len == 0) return error.Malformed;
        try f.lines.ensureUnusedCapacity(f.gpa, 1);
        try f.stations.append(f.gpa, .{
            .uuid = fields[0],
            .name = fields[1],
            .url = fields[2],
            .codec = fields[3],
            .kbps = std.fmt.parseInt(u32, fields[4], 10) catch 0,
            .country = fields[5],
            .tags = fields[6],
        });
        f.lines.appendAssumeCapacity(line);
    }
};

test "favourites are starred, kept, and unstarred" {
    const testing = std.testing;
    var path_buf: [64]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/dazzle-radio-favourites-{d}", .{linux.getpid()}, 0);
    _ = linux.unlink(file);
    defer _ = linux.unlink(file);

    const jazz: Station = .{ .uuid = "u1", .name = "Jazz\tFM", .url = "http://a/jazz", .codec = "MP3", .kbps = 128, .country = "NZ", .tags = "jazz" };
    const news: Station = .{ .uuid = "u2", .name = "News", .url = "http://a/news", .codec = "AAC", .kbps = 64, .country = "", .tags = "" };
    var f: Favourites = .init(testing.allocator);
    defer f.deinit();
    f.toggle(jazz);
    f.toggle(news);
    try testing.expectEqual(@as(?usize, 1), f.find(news));
    f.save(file);

    var g: Favourites = .init(testing.allocator);
    defer g.deinit();
    g.load(file);
    try testing.expectEqual(@as(usize, 2), g.stations.items.len);
    try testing.expectEqualStrings("Jazz FM", g.stations.items[0].name);
    try testing.expectEqualStrings("http://a/jazz", g.stations.items[0].url);
    try testing.expectEqual(@as(u32, 128), g.stations.items[0].kbps);
    try testing.expectEqualStrings("", g.stations.items[1].tags);

    g.toggle(jazz);
    try testing.expectEqual(@as(?usize, null), g.find(jazz));
    try testing.expectEqualStrings("News", g.stations.items[0].name);
}
