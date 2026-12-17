//! Radio: internet radio stations, listed by radio-browser.info, played.
//!
//!     dazzle-radio
//!
//! The most listened to stations are listed (in the system's country, or
//! everywhere), those found by name, or those starred as favourites.
//! Choosing one plays it, and what is on is shown as the station says.

const std = @import("std");
const sys = @import("sys");
const kete = @import("kete");
const kete_vc4 = @import("kete_vc4");
const locale = @import("locale");
const platform = @import("platform").platform;
const directory = @import("directory.zig");
const player = @import("player.zig");
const favourites = @import("favourites.zig");

const Directory = directory.Directory;
const Station = directory.Station;
const Player = player.Player;
const Favourites = favourites.Favourites;

const print = sys.print;
const linux = std.os.linux;

pub const min_size = [2]u32{ 320, 360 };
pub const open_size = [2]u32{ 560, 680 };

pub fn main(init: std.process.Init) u8 {
    if (platform == .dazzle) sys.logToKmsgIfStderr();
    run(init) catch |err| {
        print(sys.log_error ++ "dazzle-radio: error: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

const List = enum { popular, nearby, search, favourites };

/// What is listed and played, and what the window asked for.
const Radio = struct {
    gpa: std.mem.Allocator,
    dir: Directory,
    player: Player,
    search: kete.TextDocument,
    /// The system's country (from its language's), if it has one.
    country: ?[2]u8,
    list: List,
    favourites: Favourites,
    /// Where the favourites are kept (nowhere, if null).
    favourites_path: ?[:0]const u8,
    /// Whether the network is connected, as the network manager says (on
    /// Linux, taken to be).
    online: sys.network.Connected = .{},
    connected: bool = true,
    /// The station playing (or last played), a copy of its listing.
    current: ?Current = null,
    changed: bool = false,
    /// The media keys (on Dazzle): the shell told when it plays, or stops.
    keys: ?*sys.shell.MediaKeys = null,

    const Current = struct {
        arena: std.heap.ArenaAllocator,
        station: Station,
    };

    fn ask(r: *Radio, list: List) void {
        r.list = list;
        switch (list) {
            .popular => r.dir.ask(.popular),
            .nearby => if (r.country) |c| r.dir.ask(.{ .country = c }) else r.dir.ask(.popular),
            .search => {
                const text = std.mem.trim(u8, r.search.text(), " \t");
                if (text.len == 0) return r.ask(if (r.country != null) .nearby else .popular);
                r.dir.ask(.{ .search = text });
            },
            .favourites => {},
        }
        r.changed = true;
    }

    fn askPopular(r: *Radio) void {
        r.ask(.popular);
    }

    fn askNearby(r: *Radio) void {
        r.ask(.nearby);
    }

    fn askSearch(r: *Radio) void {
        r.ask(.search);
    }

    fn askFavourites(r: *Radio) void {
        r.ask(.favourites);
    }

    /// The stations listed: the favourites, or the directory's.
    fn shown(r: *const Radio) []const Station {
        return if (r.list == .favourites) r.favourites.stations.items else r.dir.stations;
    }

    /// `s` starred as a favourite, or not, and kept.
    fn toggleFavourite(r: *Radio, s: Station) void {
        r.favourites.toggle(s);
        if (r.favourites_path) |p| r.favourites.save(p);
        r.changed = true;
    }

    fn play(r: *Radio, s: Station) void {
        r.forget();
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        const a = arena.allocator();
        const copy: Station = .{
            .uuid = a.dupe(u8, s.uuid) catch "",
            .name = a.dupe(u8, s.name) catch "",
            .url = a.dupe(u8, s.url) catch "",
            .codec = a.dupe(u8, s.codec) catch "",
            .kbps = s.kbps,
            .country = a.dupe(u8, s.country) catch "",
            .tags = a.dupe(u8, s.tags) catch "",
        };
        r.current = .{ .arena = arena, .station = copy };
        r.player.play(copy.url, copy.kbps);
        if (r.keys) |k| k.playing(true);
        if (copy.uuid.len > 0) r.dir.countPlay(copy.uuid);
        r.changed = true;
    }

    fn forget(r: *Radio) void {
        if (r.current) |*c| c.arena.deinit();
        r.current = null;
    }

    fn stop(r: *Radio) void {
        r.player.stop();
        if (r.keys) |k| k.playing(false);
        r.changed = true;
    }

    fn playAgain(r: *Radio) void {
        const c = r.current orelse return;
        r.player.play(c.station.url, c.station.kbps);
        if (r.keys) |k| k.playing(true);
        r.changed = true;
    }

    fn isPlaying(r: *const Radio) bool {
        return r.player.info().status != .stopped and r.player.info().status != .failed;
    }

    /// A media key: play or stop (a live station has no pause), or the
    /// next or previous station in the list.
    fn mediaKey(r: *Radio, key: sys.shell.MediaKey) void {
        switch (key) {
            .play_pause => if (r.isPlaying()) r.stop() else r.playAgain(),
            .play => if (!r.isPlaying()) r.playAgain(),
            .pause, .stop => if (r.isPlaying()) r.stop(),
            .next => r.step(1),
            .previous => r.step(-1),
            .fast_forward, .rewind => {},
        }
    }

    /// The station `by` after the one playing in the list (the first, if
    /// it is not in it), played.
    fn step(r: *Radio, by: isize) void {
        const stations = r.shown();
        if (stations.len == 0) return;
        const n: isize = @intCast(stations.len);
        const at: isize = for (stations, 0..) |s, i| {
            if (r.isCurrent(s)) break @intCast(i);
        } else -by;
        r.play(stations[@intCast(@mod(at + by, n))]);
    }

    /// The network is connected again (`connected`) or not: what failed
    /// for want of it is tried again.
    fn setConnected(r: *Radio, connected: bool) void {
        if (connected == r.connected) return;
        r.connected = connected;
        r.changed = true;
        if (!connected) return;
        if (r.dir.failure.len > 0) r.ask(r.list);
        if (r.current != null and r.player.info().status == .failed) r.playAgain();
    }

    fn isCurrent(r: *const Radio, s: Station) bool {
        const c = r.current orelse return false;
        return std.mem.eql(u8, c.station.url, s.url);
    }
};

/// A station's row, pressed.
const Choice = struct {
    radio: *Radio,
    index: usize,

    fn press(c: *const Choice) void {
        const stations = c.radio.shown();
        if (c.index < stations.len) c.radio.play(stations[c.index]);
    }

    fn star(c: *const Choice) void {
        const stations = c.radio.shown();
        if (c.index < stations.len) c.radio.toggleFavourite(stations[c.index]);
    }
};

/// The window's root: the search, the list, and what is playing.
const Root = struct {
    radio: *Radio,

    pub fn build(self: *const Root, cx: *kete.BuildContext) kete.Widget {
        const r = self.radio;
        var rows: std.ArrayList(kete.Widget) = .empty;
        const a = cx.arena;
        if (!r.connected) rows.append(a, offline(cx)) catch {};
        rows.append(a, cx.make(kete.Padding{ .padding = .{ .left = 16, .right = 16, .top = 16, .bottom = 8 }, .child = cx.make(kete.Row{
            .spacing = 8,
            .cross_axis_alignment = .center,
            .children = &.{
                cx.make(kete.Expanded{ .child = cx.make(kete.TextField{
                    .doc = &r.search,
                    .placeholder = "Find a station by name",
                    .width = std.math.inf(f32),
                    .max_len = 100,
                    .on_submit = .of(r, Radio.askSearch),
                }) }),
                cx.make(kete.IconButton{ .icon = .search, .variant = .filled, .on_press = .of(r, Radio.askSearch) }),
            },
        }) })) catch {};
        var buttons: [4]kete.PillButton = undefined;
        var n: usize = 0;
        if (r.country != null) {
            buttons[n] = .{ .label = "Near you", .selected = r.list == .nearby, .on_press = .of(r, Radio.askNearby) };
            n += 1;
            buttons[n] = .{ .label = "Everywhere", .selected = r.list == .popular, .on_press = .of(r, Radio.askPopular) };
            n += 1;
        } else {
            buttons[n] = .{ .label = "Popular", .selected = r.list == .popular, .on_press = .of(r, Radio.askPopular) };
            n += 1;
        }
        buttons[n] = .{ .label = "Favourites", .selected = r.list == .favourites, .on_press = .of(r, Radio.askFavourites) };
        n += 1;
        if (r.list == .search) {
            buttons[n] = .{ .label = "Found", .selected = true };
            n += 1;
        }
        // (cx.make copies a `children` slice.)
        var pills_buf: [4]kete.Widget = undefined;
        const pills = pills_buf[0..n];
        for (pills, buttons[0..n], 0..) |*w, b, i| {
            var marked = b;
            marked.first = i == 0;
            marked.last = i == n - 1;
            w.* = cx.make(marked);
        }
        rows.append(a, cx.make(kete.Padding{ .padding = .symmetric(16, 4), .child = cx.make(kete.Align{
            .alignment = .center_left,
            .height_factor = 1,
            .child = cx.make(kete.PillBar{ .children = pills }),
        }) })) catch {};
        rows.append(a, cx.make(kete.Expanded{ .child = stationList(cx, r) })) catch {};
        if (r.current != null) rows.append(a, nowPlaying(cx, r)) catch {};
        return cx.make(kete.Column{ .cross_axis_alignment = .stretch, .children = rows.items });
    }

    /// Says the network is not connected, so stations cannot be found or
    /// played.
    fn offline(cx: *kete.BuildContext) kete.Widget {
        const t = cx.theme();
        return cx.make(kete.Padding{ .padding = .{ .left = 16, .right = 16, .top = 16 }, .child = cx.make(kete.RoundedBox{
            .color = t.surface_container_highest,
            .child = cx.make(kete.Padding{ .padding = .symmetric(16, 10), .child = cx.make(kete.Row{
                .spacing = 12,
                .cross_axis_alignment = .center,
                .children = &.{
                    cx.make(kete.Icon{ .icon = .wifi_off, .size = 24, .color = t.@"error" }),
                    cx.make(kete.Expanded{ .child = cx.make(kete.Text{
                        .text = "Not connected to a network: stations cannot be found or played",
                        .style = .{ .size = 15, .color = t.on_surface },
                    }) }),
                },
            }) }),
        }) });
    }

    fn stationList(cx: *kete.BuildContext, r: *Radio) kete.Widget {
        const t = cx.theme();
        const stations = r.shown();
        const failure = if (r.list == .favourites) "" else r.dir.failure;
        if (stations.len == 0 or failure.len > 0) {
            const message: ?[]const u8 = if (failure.len > 0)
                failure
            else if (r.list == .favourites)
                "Star a station to keep it here"
            else if (r.dir.loading)
                null
            else if (r.list == .search)
                "No stations have that name"
            else
                "No stations";
            return cx.make(kete.Align{ .child = if (message) |m| cx.make(kete.Padding{ .padding = .all(24), .child = cx.make(kete.Text{
                .text = m,
                .text_align = .center,
                .style = .{ .color = t.on_surface_variant },
            }) }) else cx.make(kete.Spinner{}) });
        }
        const list = State.of(cx, r);
        return cx.make(kete.ScrollView{ .child = cx.make(kete.Padding{
            .padding = .symmetric(8, 4),
            .child = cx.make(kete.Grid.list(stations.len, kete.ListItem.two_line_height, .of(list, State.row))),
        }) });
    }

    fn nowPlaying(cx: *kete.BuildContext, r: *Radio) kete.Widget {
        const t = cx.theme();
        const c = r.current.?;
        const info = r.player.info();
        const line = switch (info.status) {
            .stopped => "Stopped",
            .connecting => "Connecting…",
            .buffering => "Waiting for the station…",
            .failed => info.failure,
            .playing => if (info.title_len > 0) cx.arena.dupe(u8, info.title()) catch "" else "Playing",
        };
        const busy = info.status == .connecting or info.status == .buffering;
        const going = info.status != .stopped and info.status != .failed;
        return cx.make(kete.RoundedBox{ .color = t.surface_container, .child = cx.make(kete.Padding{ .padding = .{ .left = 16, .right = 12, .top = 12, .bottom = 12 }, .child = cx.make(kete.Row{
            .spacing = 12,
            .cross_axis_alignment = .center,
            .children = &.{
                if (busy) cx.make(kete.Spinner{ .size = 28 }) else cx.make(kete.Icon{ .icon = .radio, .size = 28, .color = t.primary }),
                cx.make(kete.Expanded{ .child = cx.make(kete.Column{
                    .cross_axis_alignment = .stretch,
                    .spacing = 2,
                    .children = &.{
                        cx.make(kete.Text{ .text = c.station.name, .style = .{ .size = 17 }, .wrap = false, .ellipsis = true }),
                        cx.make(kete.Text{ .text = line, .style = .{ .size = 14, .color = t.on_surface_variant }, .wrap = false, .ellipsis = true }),
                    },
                }) }),
                cx.make(kete.IconButton{
                    .icon = if (going) .stop else .play_arrow,
                    .variant = .filled,
                    .on_press = if (going) .of(r, Radio.stop) else .of(r, Radio.playAgain),
                }),
            },
        }) }) });
    }
};

/// The rows of the list, made as they come into view.
const State = struct {
    radio: *Radio,

    fn of(cx: *kete.BuildContext, r: *Radio) *const State {
        const s = cx.arena.create(State) catch unreachable;
        s.* = .{ .radio = r };
        return s;
    }

    fn row(s: *const State, cx: *kete.BuildContext, i: usize) kete.Widget {
        const r = s.radio;
        const station = r.shown()[i];
        const choice = cx.arena.create(Choice) catch unreachable;
        choice.* = .{ .radio = r, .index = i };
        const starred = r.favourites.find(station) != null;
        return cx.make(kete.ListItem{
            .headline = station.name,
            .supporting_text = describe(cx.arena, station),
            .leading_icon = .radio,
            .trailing = cx.make(kete.Tooltip{ .text = if (starred) "Remove from favourites" else "Add to favourites", .child = cx.make(kete.IconButton{
                .icon = if (starred) .star else .star_border,
                .selected = starred,
                .on_press = .of(choice, Choice.star),
            }) }),
            .selected = r.isCurrent(station),
            .on_press = .of(choice, Choice.press),
        });
    }
};

/// "Jazz, news · NZ · 128 kbit/s"
fn describe(a: std.mem.Allocator, s: Station) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    // The first few tags.
    var tags = std.mem.tokenizeScalar(u8, s.tags, ',');
    var n: usize = 0;
    while (tags.next()) |tag| : (n += 1) {
        if (n == 3) break;
        const t = std.mem.trim(u8, tag, " ");
        if (t.len == 0) continue;
        if (out.items.len > 0) out.appendSlice(a, ", ") catch {};
        if (out.items.len == 0 and std.ascii.isLower(t[0])) {
            out.append(a, std.ascii.toUpper(t[0])) catch {};
            out.appendSlice(a, t[1..]) catch {};
        } else out.appendSlice(a, t) catch {};
    }
    if (s.country.len > 0) {
        if (out.items.len > 0) out.appendSlice(a, " · ") catch {};
        out.appendSlice(a, s.country) catch {};
    }
    if (s.kbps > 0) {
        if (out.items.len > 0) out.appendSlice(a, " · ") catch {};
        out.print(a, "{d} kbit/s", .{s.kbps}) catch {};
    }
    return out.items;
}

/// The country of a language's code ("en-NZ" is NZ), if it has one.
fn countryOf(code: []const u8) ?[2]u8 {
    const dash = std.mem.indexOfScalar(u8, code, '-') orelse return null;
    const c = code[dash + 1 ..];
    if (c.len != 2 or !std.ascii.isAlphabetic(c[0]) or !std.ascii.isAlphabetic(c[1])) return null;
    return .{ std.ascii.toUpper(c[0]), std.ascii.toUpper(c[1]) };
}

fn run(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    var radio: Radio = .{
        .gpa = gpa,
        .dir = try .init(gpa),
        .player = try .init(gpa),
        .search = .{ .gpa = gpa },
        .country = countryOf(locale.load().language.code()),
        .list = .popular,
        .favourites = .init(gpa),
        .favourites_path = if (platform == .dazzle) favourites.path else null,
    };
    defer {
        radio.favourites.deinit();
        radio.player.deinit();
        radio.dir.deinit();
        radio.forget();
        radio.search.deinit();
    }
    // On Linux (for trying it out), what is played can be written to a
    // file (raw 16 bit stereo), as there is no sound manager:
    // RADIO_PCM=/tmp/radio.raw.
    if (init.environ_map.get("RADIO_PCM")) |path| radio.player.pcm_path = try gpa.dupeSentinel(u8, path, 0);
    // And the favourites kept elsewhere: RADIO_FAVOURITES=/tmp/favourites.
    if (init.environ_map.get("RADIO_FAVOURITES")) |path| radio.favourites_path = try gpa.dupeSentinel(u8, path, 0);
    if (radio.favourites_path) |p| radio.favourites.load(p);
    radio.ask(if (radio.country != null) .nearby else .popular);

    const root: Root = .{ .radio = &radio };
    const window: kete.App.WindowOptions = .{
        .title = "Radio",
        .root = .of(&root),
        .size = open_size,
        .min_size = min_size,
        .on_close_request = .close,
    };

    if (platform == .linux) {
        const app = try kete.App.init(gpa, init.io, init.minimal.environ, .{ .on_last_window_closed = .quit });
        defer app.deinit();
        _ = try app.openWindow(window);
        while (try app.step(std.time.ns_per_s / 20)) {
            if (update(&radio)) for (app.windows.items) |w| {
                w.dirty = true;
            };
        }
        return;
    }

    var host: kete_vc4.Host = undefined;
    try host.init(gpa, init.io, init.minimal.environ, .{ .app_id = "dazzle-radio" });
    defer host.deinit();
    _ = try host.app.openWindow(window);
    // What comes from the threads wakes the loop.
    host.wakeOn(radio.dir.fd(), true);
    host.wakeOn(radio.player.fd(), true);
    // The media keys, whichever window is in front.
    var keys: ?sys.shell.MediaKeys = sys.shell.MediaKeys.listen("dazzle-radio") catch null;
    defer if (keys) |*k| k.deinit();
    if (keys) |*k| {
        radio.keys = k;
        host.wakeOn(k.fd, true);
    }
    // And the network manager saying whether the network is connected (if
    // it goes, it is connected to again within a step).
    defer radio.online.deinit();
    var online_fd: ?linux.fd_t = null;
    while (true) {
        if (keys) |*k| while (k.next()) |key| radio.mediaKey(key);
        if (radio.online.poll()) |c| radio.setConnected(c);
        if (radio.online.fd != online_fd) {
            if (online_fd) |fd| host.wakeOn(fd, false);
            if (radio.online.fd) |fd| host.wakeOn(fd, true);
            online_fd = radio.online.fd;
        }
        if (update(&radio)) host.redraw();
        if (!try host.step(std.time.ns_per_s)) break;
    }
}

/// Takes what the threads have done. Returns whether anything changed.
fn update(r: *Radio) bool {
    var changed = r.changed;
    r.changed = false;
    if (r.dir.collect()) changed = true;
    if (r.player.changed()) changed = true;
    return changed;
}

test {
    _ = directory;
    _ = player;
    _ = favourites;
    _ = @import("wake.zig");
}

test "the country of a language" {
    try std.testing.expectEqual([2]u8{ 'N', 'Z' }, countryOf("en-NZ").?);
    try std.testing.expectEqual(@as(?[2]u8, null), countryOf("mi"));
    try std.testing.expectEqual(@as(?[2]u8, null), countryOf("es-419"));
}

test "a station's description" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const s: Station = .{ .uuid = "", .name = "X", .url = "", .codec = "MP3", .kbps = 128, .country = "NZ", .tags = "jazz,news, talk,rock" };
    try std.testing.expectEqualStrings("Jazz, news, talk · NZ · 128 kbit/s", describe(arena.allocator(), s));
}
