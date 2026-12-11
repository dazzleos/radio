//! HTTP, as Radio uses it: a client that trusts the system's certificate
//! authorities, and what a failure is called.

const std = @import("std");
const platform = @import("platform").platform;

/// Radio-browser asks for a name that says what is asking.
pub const user_agent = "DazzleRadio/1.0";

/// The certificate authorities trusted (Dazzle's; the usual place on Linux).
const ca_file = if (platform == .dazzle) "/os/certs/ca-certificates.pem" else "/etc/ssl/certs/ca-certificates.crt";

/// I/O for a thread that fetches. Connecting tries all of a host's
/// addresses at once, each on a thread (stations' hosts can have dozens,
/// some not answering): Zig's default allows as many threads as there are
/// cores, less one, after which they are tried one at a time, so that an
/// address that does not answer holds up the rest (on a Pi Zero, always).
pub fn threaded(gpa: std.mem.Allocator) std.Io.Threaded {
    return .init(gpa, .{ .async_limit = .limited(64) });
}

/// A client for `url`, trusting the system's authorities (for HTTPS, which
/// even an http URL can be redirected to).
pub fn client(gpa: std.mem.Allocator, io: std.Io, url: []const u8) !std.http.Client {
    var c: std.http.Client = .{ .allocator = gpa, .io = io };
    errdefer c.deinit();
    const now = std.Io.Clock.real.now(io);
    // A clock that was never set (1970) would make every certificate look
    // not yet valid: plain HTTP may still work.
    if (now.toSeconds() < 1_700_000_000) {
        if (std.ascii.startsWithIgnoreCase(url, "https:")) return error.ClockNotSet;
        return c;
    }
    c.ca_bundle.addCertsFromFilePathAbsolute(gpa, io, now, ca_file) catch {};
    if (c.ca_bundle.map.count() == 0 and std.ascii.startsWithIgnoreCase(url, "https:")) return error.CertificateIssuerNotFound;
    c.now = now;
    return c;
}

/// GETs `url` into memory (at most `max` bytes).
pub fn get(gpa: std.mem.Allocator, url: []const u8, max: usize) ![]u8 {
    var t = threaded(gpa);
    defer t.deinit();
    var c = try client(gpa, t.io(), url);
    defer c.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const result = try c.fetch(.{
        .location = .{ .url = url },
        .response_writer = &out.writer,
        .headers = .{ .user_agent = .{ .override = user_agent } },
        .keep_alive = false,
    });
    if (result.status != .ok) return error.HttpError;
    if (out.written().len > max) return error.TooBig;
    return out.toOwnedSlice();
}

/// What went wrong, for the window.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.ClockNotSet => "The clock is not set yet",
        error.UnknownHostName, error.NameServerFailure, error.TemporaryNameServerFailure => "The station could not be found: is the network connected?",
        error.ConnectionRefused, error.NetworkUnreachable, error.HostUnreachable, error.ConnectionTimedOut => "The station could not be reached",
        error.HttpError => "The station is not sending",
        error.CertificateIssuerNotFound, error.TlsInitializationFailed, error.TlsAlert, error.TlsFailure => "The station's secure connection did not work",
        else => "The station could not be played",
    };
}
