//! What a thread wakes the window's loop with (the loop waits on `fd`):
//! an eventfd.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");

pub const Wake = struct {
    fd_: linux.fd_t,

    pub fn init() !Wake {
        const rc = try sys.check(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
        return .{ .fd_ = @intCast(rc) };
    }

    pub fn deinit(w: *Wake) void {
        sys.close(w.fd_);
    }

    /// Readable once woken, until `take`.
    pub fn fd(w: *const Wake) linux.fd_t {
        return w.fd_;
    }

    /// Wakes it (from any thread).
    pub fn signal(w: *const Wake) void {
        const one: u64 = 1;
        _ = linux.write(w.fd_, std.mem.asBytes(&one), 8);
    }

    /// Whether it was woken since last taken.
    pub fn take(w: *const Wake) bool {
        var n: u64 = 0;
        return linux.errno(linux.read(w.fd_, std.mem.asBytes(&n), 8)) == .SUCCESS;
    }
};

test "woken, then taken" {
    var w = try Wake.init();
    defer w.deinit();
    try std.testing.expect(!w.take());
    w.signal();
    w.signal();
    try std.testing.expect(w.take());
    try std.testing.expect(!w.take());
}
