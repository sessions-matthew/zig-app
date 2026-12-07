//! Ergonomic monotonic clocks (`Instant`, `Stopwatch`), human-readable `Duration`,
//! and UTC proleptic Gregorian `DateTime` with ISO-8601 / RFC-3339 parsing & formatting.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const str_mod = if (config.enable_strings) @import("str") else struct {};

pub const Duration = struct {
    ns: i96,

    pub const zero: Duration = .{ .ns = 0 };

    pub fn fromNanoseconds(ns: i96) Duration {
        return .{ .ns = ns };
    }

    pub fn fromMicroseconds(us: i64) Duration {
        return .{ .ns = @as(i96, us) * std.time.ns_per_us };
    }

    pub fn fromMilliseconds(ms: i64) Duration {
        return .{ .ns = @as(i96, ms) * std.time.ns_per_ms };
    }

    pub fn fromSeconds(s: i64) Duration {
        return .{ .ns = @as(i96, s) * std.time.ns_per_s };
    }

    pub fn fromMinutes(m: i64) Duration {
        return .{ .ns = @as(i96, m) * 60 * std.time.ns_per_s };
    }

    pub fn fromHours(h: i64) Duration {
        return .{ .ns = @as(i96, h) * 3600 * std.time.ns_per_s };
    }

    pub fn fromDays(d: i64) Duration {
        return .{ .ns = @as(i96, d) * 86400 * std.time.ns_per_s };
    }

    pub fn asNanoseconds(self: Duration) i96 {
        return self.ns;
    }

    pub fn asMicroseconds(self: Duration) i64 {
        return @intCast(@divTrunc(self.ns, std.time.ns_per_us));
    }

    pub fn asMilliseconds(self: Duration) i64 {
        return @intCast(@divTrunc(self.ns, std.time.ns_per_ms));
    }

    pub fn asSeconds(self: Duration) i64 {
        return @intCast(@divTrunc(self.ns, std.time.ns_per_s));
    }

    pub fn asSecondsFloat(self: Duration) f64 {
        return @as(f64, @floatFromInt(self.ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
    }

    pub fn add(self: Duration, other: Duration) Duration {
        return .{ .ns = self.ns + other.ns };
    }

    pub fn sub(self: Duration, other: Duration) Duration {
        return .{ .ns = self.ns - other.ns };
    }

    pub fn eql(self: Duration, other: Duration) bool {
        return self.ns == other.ns;
    }

    pub fn toStd(self: Duration) std.Io.Duration {
        return .{ .nanoseconds = self.ns };
    }

    /// Parses Go-style duration literals such as `"150ms"`, `"2s"`, `"1h30m"`, `"1.5s"`, `"-500us"`.
    pub fn parse(text_raw: []const u8) error{InvalidDuration}!Duration {
        const text = std.mem.trim(u8, text_raw, " \t\r\n");
        if (text.len == 0) return error.InvalidDuration;

        var idx: usize = 0;
        var sign: i96 = 1;
        if (text[0] == '-') {
            sign = -1;
            idx += 1;
        } else if (text[0] == '+') {
            idx += 1;
        }
        if (idx >= text.len) return error.InvalidDuration;
        if (std.mem.eql(u8, text[idx..], "0")) return .zero;

        var total: i96 = 0;
        while (idx < text.len) {
            const num_start = idx;
            var saw_digit = false;
            var saw_dot = false;
            while (idx < text.len) : (idx += 1) {
                const c = text[idx];
                if (c >= '0' and c <= '9') {
                    saw_digit = true;
                } else if (c == '.' and !saw_dot) {
                    saw_dot = true;
                } else {
                    break;
                }
            }
            if (!saw_digit) return error.InvalidDuration;
            const num_str = text[num_start..idx];

            const unit_start = idx;
            while (idx < text.len and ((text[idx] >= 'a' and text[idx] <= 'z') or (text[idx] >= 'A' and text[idx] <= 'Z'))) : (idx += 1) {}
            if (unit_start == idx) return error.InvalidDuration;
            const unit = text[unit_start..idx];

            const unit_ns: i96 = if (std.mem.eql(u8, unit, "ns"))
                1
            else if (std.mem.eql(u8, unit, "us"))
                std.time.ns_per_us
            else if (std.mem.eql(u8, unit, "ms"))
                std.time.ns_per_ms
            else if (std.mem.eql(u8, unit, "s"))
                std.time.ns_per_s
            else if (std.mem.eql(u8, unit, "m"))
                60 * std.time.ns_per_s
            else if (std.mem.eql(u8, unit, "h"))
                3600 * std.time.ns_per_s
            else if (std.mem.eql(u8, unit, "d"))
                86400 * std.time.ns_per_s
            else
                return error.InvalidDuration;

            if (saw_dot) {
                const f = std.fmt.parseFloat(f64, num_str) catch return error.InvalidDuration;
                const scaled: i96 = @intFromFloat(@round(f * @as(f64, @floatFromInt(unit_ns))));
                total += scaled;
            } else {
                const n = std.fmt.parseInt(i96, num_str, 10) catch return error.InvalidDuration;
                total += n * unit_ns;
            }
        }
        return .{ .ns = sign * total };
    }

    pub fn format(self: Duration, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const abs_ns = if (self.ns < 0) -self.ns else self.ns;
        if (self.ns < 0) try writer.writeByte('-');
        if (abs_ns == 0) {
            try writer.writeAll("0s");
        } else if (abs_ns < std.time.ns_per_us) {
            try writer.print("{d}ns", .{abs_ns});
        } else if (abs_ns < std.time.ns_per_ms) {
            try writer.print("{d}us", .{@divTrunc(abs_ns, std.time.ns_per_us)});
        } else if (abs_ns < std.time.ns_per_s) {
            try writer.print("{d}ms", .{@divTrunc(abs_ns, std.time.ns_per_ms)});
        } else {
            const ms = @divTrunc(abs_ns, std.time.ns_per_ms);
            const secs = @divTrunc(ms, 1000);
            const rem_ms = @rem(ms, 1000);
            if (rem_ms == 0) {
                try writer.print("{d}s", .{secs});
            } else {
                try writer.print("{d}.{d:0>3}s", .{ secs, @as(u64, @intCast(rem_ms)) });
            }
        }
    }
};

/// Monotonic timestamp wrapper for elapsed-time measurements.
pub const Instant = struct {
    raw: std.Io.Timestamp,

    pub const now = if (config.is_ambient) struct {
        pub fn now() Instant {
            return .{ .raw = std.Io.Timestamp.now(runtime.defaultIo(), .awake) };
        }
    }.now else struct {
        pub fn now(io: std.Io) Instant {
            return .{ .raw = std.Io.Timestamp.now(io, .awake) };
        }
    }.now;

    pub fn since(later: Instant, earlier: Instant) Duration {
        return .{ .ns = earlier.raw.durationTo(later.raw).nanoseconds };
    }

    pub const elapsed = if (config.is_ambient) struct {
        pub fn elapsed(self: Instant) Duration {
            return Instant.now().since(self);
        }
    }.elapsed else struct {
        pub fn elapsed(self: Instant, io: std.Io) Duration {
            return Instant.now(io).since(self);
        }
    }.elapsed;

    pub fn add(self: Instant, d: Duration) Instant {
        return .{ .raw = self.raw.addDuration(d.toStd()) };
    }
};

/// Ergonomic elapsed stopwatch.
pub const Stopwatch = struct {
    started: Instant,

    pub const start = if (config.is_ambient) struct {
        pub fn start() Stopwatch {
            return .{ .started = Instant.now() };
        }
    }.start else struct {
        pub fn start(io: std.Io) Stopwatch {
            return .{ .started = Instant.now(io) };
        }
    }.start;

    pub const elapsed = if (config.is_ambient) struct {
        pub fn elapsed(self: Stopwatch) Duration {
            return self.started.elapsed();
        }
    }.elapsed else struct {
        pub fn elapsed(self: Stopwatch, io: std.Io) Duration {
            return self.started.elapsed(io);
        }
    }.elapsed;

    pub const lap = if (config.is_ambient) struct {
        pub fn lap(self: *Stopwatch) Duration {
            const cur = Instant.now();
            const d = cur.since(self.started);
            self.started = cur;
            return d;
        }
    }.lap else struct {
        pub fn lap(self: *Stopwatch, io: std.Io) Duration {
            const cur = Instant.now(io);
            const d = cur.since(self.started);
            self.started = cur;
            return d;
        }
    }.lap;
};

pub const CivilFields = struct {
    year: i32,
    month: u8, // 1..12
    day: u8, // 1..31
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    nanosecond: u32 = 0,
};

fn isLeapYear(year: i32) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

fn daysInMonth(year: i32, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

/// Howard Hinnant's proleptic Gregorian days-since-epoch conversion (1970-01-01 == 0).
fn daysFromCivil(year_in: i32, month: u8, day: u8) i64 {
    const y: i64 = @as(i64, year_in) - @intFromBool(month <= 2);
    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400; // [0, 399]
    const m: i64 = month;
    const d: i64 = day;
    const doy: i64 = @divTrunc(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + d - 1;
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn civilFromDays(z_in: i64) struct { year: i32, month: u8, day: u8 } {
    const z: i64 = z_in + 719468;
    const era: i64 = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp: i64 = @divTrunc(5 * doy + 2, 153);
    const d: i64 = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m: i64 = mp + (if (mp < 10) @as(i64, 3) else -9);
    return .{
        .year = @intCast(y + @intFromBool(m <= 2)),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

/// UTC calendar DateTime backed by nanoseconds since the Unix epoch (1970-01-01T00:00:00Z).
pub const DateTime = struct {
    epoch_ns: i96,

    pub const epoch: DateTime = .{ .epoch_ns = 0 };

    pub const nowUtc = if (config.is_ambient) struct {
        pub fn nowUtc() DateTime {
            return .{ .epoch_ns = std.Io.Timestamp.now(runtime.defaultIo(), .real).nanoseconds };
        }
    }.nowUtc else struct {
        pub fn nowUtc(io: std.Io) DateTime {
            return .{ .epoch_ns = std.Io.Timestamp.now(io, .real).nanoseconds };
        }
    }.nowUtc;

    pub fn fromUnixSeconds(sec: i64) DateTime {
        return .{ .epoch_ns = @as(i96, sec) * std.time.ns_per_s };
    }

    pub fn fromUnixMillis(ms: i64) DateTime {
        return .{ .epoch_ns = @as(i96, ms) * std.time.ns_per_ms };
    }

    pub fn fromCivil(c: CivilFields) error{InvalidDateTime}!DateTime {
        if (c.month < 1 or c.month > 12) return error.InvalidDateTime;
        const dim = daysInMonth(c.year, c.month);
        if (c.day < 1 or c.day > dim) return error.InvalidDateTime;
        if (c.hour > 23 or c.minute > 59 or c.second > 59 or c.nanosecond >= std.time.ns_per_s) {
            return error.InvalidDateTime;
        }
        const days = daysFromCivil(c.year, c.month, c.day);
        const total_sec = days * 86400 +
            @as(i64, c.hour) * 3600 +
            @as(i64, c.minute) * 60 +
            @as(i64, c.second);
        return .{
            .epoch_ns = @as(i96, total_sec) * std.time.ns_per_s + @as(i96, c.nanosecond),
        };
    }

    pub fn toCivil(self: DateTime) CivilFields {
        const total_sec: i64 = @intCast(@divFloor(self.epoch_ns, std.time.ns_per_s));
        const ns: u32 = @intCast(@mod(self.epoch_ns, std.time.ns_per_s));
        const days: i64 = @divFloor(total_sec, 86400);
        const rem_sec: i64 = @mod(total_sec, 86400);
        const cal = civilFromDays(days);
        return .{
            .year = cal.year,
            .month = cal.month,
            .day = cal.day,
            .hour = @intCast(@divTrunc(rem_sec, 3600)),
            .minute = @intCast(@divTrunc(@mod(rem_sec, 3600), 60)),
            .second = @intCast(@mod(rem_sec, 60)),
            .nanosecond = ns,
        };
    }

    pub fn unixSeconds(self: DateTime) i64 {
        return @intCast(@divFloor(self.epoch_ns, std.time.ns_per_s));
    }

    pub fn unixMillis(self: DateTime) i64 {
        return @intCast(@divFloor(self.epoch_ns, std.time.ns_per_ms));
    }

    pub fn add(self: DateTime, d: Duration) DateTime {
        return .{ .epoch_ns = self.epoch_ns + d.ns };
    }

    pub fn diff(self: DateTime, other: DateTime) Duration {
        return .{ .ns = self.epoch_ns - other.epoch_ns };
    }

    pub fn eql(self: DateTime, other: DateTime) bool {
        return self.epoch_ns == other.epoch_ns;
    }

    /// Formats into a stack buffer as RFC-3339 UTC (`YYYY-MM-DDTHH:MM:SSZ` or `.mmmZ` when subsecond != 0).
    pub fn formatIsoBuf(self: DateTime, buf: *[36]u8) []const u8 {
        const c = self.toCivil();
        const year_u: u32 = @intCast(@max(0, c.year));
        const ms = c.nanosecond / std.time.ns_per_ms;
        if (ms > 0) {
            return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
                year_u, c.month, c.day, c.hour, c.minute, c.second, ms,
            }) catch unreachable;
        }
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            year_u, c.month, c.day, c.hour, c.minute, c.second,
        }) catch unreachable;
    }

    pub const formatIso = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
        pub fn formatIso(self: DateTime) config.OomResult(str_mod.String) {
            var buf: [36]u8 = undefined;
            return str_mod.String.from(self.formatIsoBuf(&buf));
        }
    }.formatIso else struct {
        pub fn formatIso(self: DateTime, alloc: std.mem.Allocator) config.OomResult(str_mod.String) {
            var buf: [36]u8 = undefined;
            return str_mod.String.from(alloc, self.formatIsoBuf(&buf));
        }
    }.formatIso;

    /// Parses RFC-3339 / ISO-8601 strings (`YYYY-MM-DDTHH:MM:SS[.fff...](Z|+HH:MM|-HH:MM)`).
    pub fn parseIso(text: []const u8) error{InvalidDateTime}!DateTime {
        if (text.len < 20) return error.InvalidDateTime;
        if (text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != 't' and text[10] != ' ') or text[13] != ':' or text[16] != ':') {
            return error.InvalidDateTime;
        }
        const year = std.fmt.parseInt(i32, text[0..4], 10) catch return error.InvalidDateTime;
        const month = std.fmt.parseInt(u8, text[5..7], 10) catch return error.InvalidDateTime;
        const day = std.fmt.parseInt(u8, text[8..10], 10) catch return error.InvalidDateTime;
        const hour = std.fmt.parseInt(u8, text[11..13], 10) catch return error.InvalidDateTime;
        const minute = std.fmt.parseInt(u8, text[14..16], 10) catch return error.InvalidDateTime;
        const second = std.fmt.parseInt(u8, text[17..19], 10) catch return error.InvalidDateTime;

        var idx: usize = 19;
        var nanosecond: u32 = 0;
        if (idx < text.len and text[idx] == '.') {
            idx += 1;
            const frac_start = idx;
            while (idx < text.len and text[idx] >= '0' and text[idx] <= '9') : (idx += 1) {}
            if (idx == frac_start) return error.InvalidDateTime;
            var scale: u32 = 100_000_000;
            for (text[frac_start..@min(idx, frac_start + 9)]) |ch| {
                nanosecond += @as(u32, ch - '0') * scale;
                scale /= 10;
            }
        }

        if (idx >= text.len) return error.InvalidDateTime;
        var tz_offset_sec: i64 = 0;
        if (text[idx] == 'Z' or text[idx] == 'z') {
            if (idx + 1 != text.len) return error.InvalidDateTime;
        } else if (text[idx] == '+' or text[idx] == '-') {
            const sign: i64 = if (text[idx] == '-') -1 else 1;
            if (idx + 6 != text.len or text[idx + 3] != ':') return error.InvalidDateTime;
            const off_h = std.fmt.parseInt(i64, text[idx + 1 .. idx + 3], 10) catch return error.InvalidDateTime;
            const off_m = std.fmt.parseInt(i64, text[idx + 4 .. idx + 6], 10) catch return error.InvalidDateTime;
            if (off_h > 23 or off_m > 59) return error.InvalidDateTime;
            tz_offset_sec = sign * (off_h * 3600 + off_m * 60);
        } else {
            return error.InvalidDateTime;
        }

        const local_dt = try DateTime.fromCivil(.{
            .year = year,
            .month = month,
            .day = day,
            .hour = hour,
            .minute = minute,
            .second = second,
            .nanosecond = nanosecond,
        });
        return .{ .epoch_ns = local_dt.epoch_ns - @as(i96, tz_offset_sec) * std.time.ns_per_s };
    }

    pub fn format(self: DateTime, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [36]u8 = undefined;
        try writer.writeAll(self.formatIsoBuf(&buf));
    }

    pub fn jsonStringify(self: DateTime, jw: anytype) !void {
        var buf: [36]u8 = undefined;
        try jw.write(self.formatIsoBuf(&buf));
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !DateTime {
        const s = try std.json.innerParse([]const u8, alloc, source, options);
        return parseIso(s) catch return error.UnexpectedToken;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Duration parsing, Stopwatch, and monotonic Instant" {
    const d1 = try Duration.parse("1h30m");
    try std.testing.expectEqual(@as(i64, 5400), d1.asSeconds());

    const d2 = try Duration.parse("250ms");
    try std.testing.expectEqual(@as(i64, 250), d2.asMilliseconds());

    const d3 = try Duration.parse("-1.5s");
    try std.testing.expectEqual(@as(i64, -1500), d3.asMilliseconds());

    const io = if (config.is_ambient) runtime.defaultIo() else std.testing.io;
    var sw = if (config.is_ambient) Stopwatch.start() else Stopwatch.start(io);
    try io.sleep(.fromMilliseconds(5), .awake);
    const el = if (config.is_ambient) sw.elapsed() else sw.elapsed(io);
    try std.testing.expect(el.asNanoseconds() > 0);
    _ = if (config.is_ambient) sw.lap() else sw.lap(io);
}

test "DateTime leap years and RFC-3339 ISO parsing & formatting" {
    const leap = try DateTime.fromCivil(.{ .year = 2024, .month = 2, .day = 29, .hour = 12, .minute = 0, .second = 0 });
    var buf: [36]u8 = undefined;
    try std.testing.expectEqualStrings("2024-02-29T12:00:00Z", leap.formatIsoBuf(&buf));

    const century_leap = try DateTime.parseIso("2000-02-29T23:59:59.250Z");
    const c_fields = century_leap.toCivil();
    try std.testing.expectEqual(@as(i32, 2000), c_fields.year);
    try std.testing.expectEqual(@as(u8, 29), c_fields.day);
    try std.testing.expectEqualStrings("2000-02-29T23:59:59.250Z", century_leap.formatIsoBuf(&buf));

    const zoned = try DateTime.parseIso("2026-11-28T09:03:40-08:00");
    try std.testing.expectEqualStrings("2026-11-28T17:03:40Z", zoned.formatIsoBuf(&buf));

    try std.testing.expectError(error.InvalidDateTime, DateTime.fromCivil(.{ .year = 2025, .month = 2, .day = 29 }));
}
