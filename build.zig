//! Radio, internet radio for Dazzle: built with Dazzle's modules and tools
//! (see Dazzle's build.zig, `addApp`).
//!
//!     zig build          the program, and its archive and catalogue (zig-out/apps)
//!     zig build test     its tests, on this computer
//!
//! With a Dazzle (or kete) checkout of your own beside it:
//! `zig build --fork=../dazzle`.

const std = @import("std");
const dazzle = @import("dazzle");

pub fn build(b: *std.Build) void {
    _ = dazzle.addApp(b, .{
        .name = "dazzle-radio",
        .icon = .radio,
        .title = "Radio",
        .description = "Internet radio stations from around the world",
        .about = "Listen to internet radio: thousands of stations from around the world, listed by radio-browser.info, a directory anyone can add to.",
    });
}
