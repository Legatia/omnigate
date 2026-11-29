//! Which provider keys this data plane does not have.
//!
//! Each upstream in the config names the environment variable that holds
//! its key (`api_key_env`). A variable that is not set, or is empty, is not
//! an error: the request is sent without a key and the provider refuses it
//! (a 401, which is not a reason to try the route's next target). So it is
//! said instead: logged when the set of missing names changes, and reported
//! to the control plane with every config poll, as the request header
//!
//!     x-omnigate-keys-missing: ANTHROPIC_API_KEY,XAI_API_KEY
//!
//! (empty when every key is there), next to `x-omnigate-instance`. The
//! dashboard shows it per upstream. Only names travel, never a value.
//!
//! Only names of letters, digits, `_`, `.` and `-` up to `max_name` bytes
//! are reported; any other name is left out, and the dashboard then has no
//! report for it. The header is cut at `max_header` bytes.

const std = @import("std");
const config = @import("config.zig");

pub const header_missing = "x-omnigate-keys-missing";
pub const header_instance = "x-omnigate-instance";

pub const max_name = 128;
pub const max_header = 4096;

fn reportable(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '.', '-' => {},
        else => return false,
    };
    return true;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The key variables `upstreams` name that are unset or empty in `env`:
/// sorted, each once, joined by commas. Caller owns the result.
pub fn missing(gpa: std.mem.Allocator, upstreams: []const config.Upstream, env: *const std.process.Environ.Map) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    for (upstreams) |u| {
        if (!reportable(u.api_key_env)) continue;
        const value = env.get(u.api_key_env) orelse "";
        if (value.len != 0) continue;
        for (names.items) |n| {
            if (std.mem.eql(u8, n, u.api_key_env)) break;
        } else try names.append(gpa, u.api_key_env);
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (names.items) |n| {
        const extra = n.len + @intFromBool(out.items.len > 0);
        if (out.items.len + extra > max_header) break;
        if (out.items.len > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, n);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn up(name: []const u8, env: []const u8) config.Upstream {
    return .{ .name = name, .kind = .openai, .base_url = "http://x", .api_key_env = env };
}

test "the key variables that are unset or empty, sorted, each once" {
    const gpa = testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("OPENAI_API_KEY", "sk-not-shown");
    try env.put("EMPTY_KEY", "");

    const ups = [_]config.Upstream{
        up("openai", "OPENAI_API_KEY"),
        up("xai", "XAI_API_KEY"),
        up("anthropic", "ANTHROPIC_API_KEY"),
        up("empty", "EMPTY_KEY"),
        up("xai-2", "XAI_API_KEY"),
        up("odd", "BAD NAME\r\nx-injected: 1"),
    };
    const got = try missing(gpa, &ups, &env);
    defer gpa.free(got);
    try testing.expectEqualStrings("ANTHROPIC_API_KEY,EMPTY_KEY,XAI_API_KEY", got);
    // the value of a key that is there never appears
    try testing.expect(std.mem.indexOf(u8, got, "sk-") == null);

    const none = try missing(gpa, ups[0..1], &env);
    defer gpa.free(none);
    try testing.expectEqualStrings("", none);
}

test "the report is cut at its limit, at a whole name" {
    const gpa = testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var ups: std.ArrayList(config.Upstream) = .empty;
    defer ups.deinit(gpa);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    for (0..200) |i| {
        const n = try std.fmt.allocPrint(gpa, "KEY_{d:0>3}_XXXXXXXXXXXXXXXXXXXXXXXXXXXXXX", .{i});
        try names.append(gpa, n);
        try ups.append(gpa, up("u", n));
    }
    const got = try missing(gpa, ups.items, &env);
    defer gpa.free(got);
    try testing.expect(got.len <= max_header);
    try testing.expect(got[got.len - 1] == 'X');
}
