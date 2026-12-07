//! Ergonomic filesystem, path, and subprocess batteries wrapping Zig 0.17 `std.Io.Dir` & `std.process`.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const errors = if (config.enable_errors) @import("errors") else struct {};
const str_mod = if (config.enable_strings) @import("str") else struct {};
const col_mod = if (config.enable_collections) @import("collections") else struct {};

pub const path = @import("path.zig");
pub const proc = @import("proc.zig");
pub const CommandResult = proc.CommandResult;
pub const RunOpts = proc.RunOpts;

pub const DirEntry = if (!config.enable_strings) struct {
    kind: std.Io.File.Kind,
} else struct {
    name: str_mod.String,
    kind: std.Io.File.Kind,
};

/// Zero-allocation stackless iterator splitting text into lines (stripping `\n` and `\r\n`),
/// compatible with `.seq()` for lazy Kotlin-style line pipelines.
pub const LineIterator = struct {
    text: []const u8,
    pos: usize = 0,

    pub const Item = []const u8;

    pub fn next(self: *LineIterator) ?[]const u8 {
        if (self.pos >= self.text.len) return null;
        if (std.mem.indexOfScalarPos(u8, self.text, self.pos, '\n')) |nl| {
            var end = nl;
            if (end > self.pos and self.text[end - 1] == '\r') end -= 1;
            const out = self.text[self.pos..end];
            self.pos = nl + 1;
            return out;
        }
        var end = self.text.len;
        if (end > self.pos and self.text[end - 1] == '\r') end -= 1;
        const out = self.text[self.pos..end];
        self.pos = self.text.len;
        return out;
    }

    pub const seq = if (config.enable_collections) struct {
        pub fn seq(self: LineIterator) col_mod.Sequence(LineIterator) {
            return .{ .iter = self };
        }
    }.seq else void;
};

pub fn lines(text: []const u8) LineIterator {
    return .{ .text = text };
}

fn recordFsErr(err: anytype, comptime op: []const u8, file_path: []const u8) @TypeOf(err) {
    if (comptime config.enable_errors) {
        return errors.fail(err, "{s} '{s}': {s}", .{ op, file_path, @errorName(err) });
    }
    return err;
}

fn existsImpl(io: std.Io, file_path: []const u8) bool {
    std.Io.Dir.cwd().access(io, file_path, .{}) catch return false;
    return true;
}

fn readBytesImpl(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, file_path, alloc, .unlimited) catch |err|
        return recordFsErr(err, "reading", file_path);
}

fn readTextImpl(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8) !str_mod.String {
    const bytes = try readBytesImpl(alloc, io, file_path);
    return str_mod.String.adoptOwnedSlice(alloc, bytes);
}

fn writeTextImpl(io: std.Io, file_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(file_path)) |parent| {
        if (parent.len > 0) {
            std.Io.Dir.cwd().createDirPath(io, parent) catch |err|
                return recordFsErr(err, "creating parent dir for", file_path);
        }
    }
    std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = file_path,
        .data = data,
    }) catch |err| return recordFsErr(err, "writing", file_path);
}

fn appendTextImpl(io: std.Io, file_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(file_path)) |parent| {
        if (parent.len > 0) {
            std.Io.Dir.cwd().createDirPath(io, parent) catch |err|
                return recordFsErr(err, "creating parent dir for", file_path);
        }
    }
    var file = std.Io.Dir.cwd().openFile(io, file_path, .{ .mode = .write_only }) catch |err| switch (err) {
        error.FileNotFound => return writeTextImpl(io, file_path, data),
        else => return recordFsErr(err, "opening for append", file_path),
    };
    defer file.close(io);

    const end_pos = file.length(io) catch |err|
        return recordFsErr(err, "sizing", file_path);
    file.writePositionalAll(io, data, end_pos) catch |err|
        return recordFsErr(err, "appending", file_path);
}

fn removeFileImpl(io: std.Io, file_path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io, file_path) catch |err|
        return recordFsErr(err, "removing", file_path);
}

fn makeDirsImpl(io: std.Io, dir_path: []const u8) !void {
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err|
        return recordFsErr(err, "creating directory", dir_path);
}

fn removeTreeImpl(io: std.Io, dir_path: []const u8) !void {
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch |err|
        return recordFsErr(err, "removing tree", dir_path);
}

fn listDirImpl(
    alloc: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
) !col_mod.List(DirEntry) {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err|
        return recordFsErr(err, "listing", dir_path);
    defer dir.close(io);

    var out = if (comptime config.is_ambient) col_mod.List(DirEntry).init() else col_mod.List(DirEntry).init(alloc);
    errdefer {
        for (out.items()) |*entry| entry.name.deinitWithAlloc(if (comptime config.is_ambient) runtime.atomicAllocator() else alloc);
        out.deinit();
    }

    const name_alloc = if (comptime config.is_ambient) runtime.atomicAllocator() else alloc;
    var it = dir.iterate();
    while (it.next(io) catch |err| return recordFsErr(err, "iterating", dir_path)) |entry| {
        const s = try str_mod.String.fromWithAlloc(name_alloc, entry.name);
        try out.appendFallible(.{ .name = s, .kind = entry.kind });
    }
    return out;
}

pub const exists = if (config.is_ambient) struct {
    pub fn exists(file_path: []const u8) bool {
        return existsImpl(runtime.defaultIo(), file_path);
    }
}.exists else struct {
    pub fn exists(io: std.Io, file_path: []const u8) bool {
        return existsImpl(io, file_path);
    }
}.exists;

pub const readBytes = if (config.is_ambient) struct {
    pub fn readBytes(file_path: []const u8) ![]u8 {
        return readBytesImpl(runtime.atomicAllocator(), runtime.defaultIo(), file_path);
    }
}.readBytes else struct {
    pub fn readBytes(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8) ![]u8 {
        return readBytesImpl(alloc, io, file_path);
    }
}.readBytes;

pub const readText = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn readText(file_path: []const u8) !str_mod.String {
        return readTextImpl(runtime.atomicAllocator(), runtime.defaultIo(), file_path);
    }
}.readText else struct {
    pub fn readText(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8) !str_mod.String {
        return readTextImpl(alloc, io, file_path);
    }
}.readText;

pub const writeText = if (config.is_ambient) struct {
    pub fn writeText(file_path: []const u8, data: []const u8) !void {
        return writeTextImpl(runtime.defaultIo(), file_path, data);
    }
}.writeText else struct {
    pub fn writeText(io: std.Io, file_path: []const u8, data: []const u8) !void {
        return writeTextImpl(io, file_path, data);
    }
}.writeText;

pub const appendText = if (config.is_ambient) struct {
    pub fn appendText(file_path: []const u8, data: []const u8) !void {
        return appendTextImpl(runtime.defaultIo(), file_path, data);
    }
}.appendText else struct {
    pub fn appendText(io: std.Io, file_path: []const u8, data: []const u8) !void {
        return appendTextImpl(io, file_path, data);
    }
}.appendText;

pub const removeFile = if (config.is_ambient) struct {
    pub fn removeFile(file_path: []const u8) !void {
        return removeFileImpl(runtime.defaultIo(), file_path);
    }
}.removeFile else struct {
    pub fn removeFile(io: std.Io, file_path: []const u8) !void {
        return removeFileImpl(io, file_path);
    }
}.removeFile;

pub const makeDirs = if (config.is_ambient) struct {
    pub fn makeDirs(dir_path: []const u8) !void {
        return makeDirsImpl(runtime.defaultIo(), dir_path);
    }
}.makeDirs else struct {
    pub fn makeDirs(io: std.Io, dir_path: []const u8) !void {
        return makeDirsImpl(io, dir_path);
    }
}.makeDirs;

pub const removeTree = if (config.is_ambient) struct {
    pub fn removeTree(dir_path: []const u8) !void {
        return removeTreeImpl(runtime.defaultIo(), dir_path);
    }
}.removeTree else struct {
    pub fn removeTree(io: std.Io, dir_path: []const u8) !void {
        return removeTreeImpl(io, dir_path);
    }
}.removeTree;

pub const listDir = if (!(config.enable_strings and config.enable_collections)) struct {} else if (config.is_ambient) struct {
    pub fn listDir(dir_path: []const u8) !col_mod.List(DirEntry) {
        return listDirImpl(runtime.defaultAllocator(), runtime.defaultIo(), dir_path);
    }
}.listDir else struct {
    pub fn listDir(alloc: std.mem.Allocator, io: std.Io, dir_path: []const u8) !col_mod.List(DirEntry) {
        return listDirImpl(alloc, io, dir_path);
    }
}.listDir;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Filesystem write/append/read, lines.seq(), listDir, path, and proc.run" {
    const io = if (config.is_ambient) runtime.defaultIo() else std.testing.io;
    const alloc = if (config.is_ambient) runtime.atomicAllocator() else std.testing.allocator;

    const suffix = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var tmp_buf: [128]u8 = undefined;
    const tmp_dir = try std.fmt.bufPrint(&tmp_buf, ".zig-cache/tmp_zhigh_fs_{d}_{s}", .{
        @as(u64, @intCast(@mod(suffix, 1_000_000_000))),
        if (config.is_ambient) "amb" else "exp",
    });

    defer {
        if (config.is_ambient) removeTree(tmp_dir) catch {} else removeTree(io, tmp_dir) catch {};
    }

    if (config.is_ambient) try makeDirs(tmp_dir) else try makeDirs(io, tmp_dir);

    var joined = if (config.is_ambient)
        try config.asErrorUnion(path.join(&.{ tmp_dir, "sub", "notes.txt" }))
    else
        try config.asErrorUnion(path.join(alloc, &.{ tmp_dir, "sub", "notes.txt" }));
    defer if (config.is_ambient) joined.deinit() else joined.deinit(alloc);

    try std.testing.expectEqualStrings("notes", path.stem(joined.bytes()));
    try std.testing.expectEqualStrings(".txt", path.extension(joined.bytes()));

    if (config.is_ambient) {
        try writeText(joined.bytes(), "alpha\nbeta\r\n");
        try appendText(joined.bytes(), "gamma\n");
        try std.testing.expect(exists(joined.bytes()));
    } else {
        try writeText(io, joined.bytes(), "alpha\nbeta\r\n");
        try appendText(io, joined.bytes(), "gamma\n");
        try std.testing.expect(exists(io, joined.bytes()));
    }

    if (comptime config.enable_strings and config.enable_collections) {
        var content = if (config.is_ambient) try readText(joined.bytes()) else try readText(alloc, io, joined.bytes());
        defer if (config.is_ambient) content.deinit() else content.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 3), lines(content.bytes()).seq().count());

        const sub_dir = path.dirname(joined.bytes()).?;
        var entries = if (config.is_ambient) try listDir(sub_dir) else try listDir(std.testing.allocator, io, sub_dir);
        defer {
            for (entries.items()) |*e| {
                if (config.is_ambient) e.name.deinit() else e.name.deinit(std.testing.allocator);
            }
            entries.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), entries.len());
        try std.testing.expectEqualStrings("notes.txt", entries.constItems()[0].name.bytes());
    }

    // Missing file propagates rich error diagnostic
    const miss_res = if (config.is_ambient) readText(".zig-cache/does_not_exist_zhigh.txt") else readText(alloc, io, ".zig-cache/does_not_exist_zhigh.txt");
    try std.testing.expectError(error.FileNotFound, miss_res);
    if (comptime config.enable_errors) {
        try std.testing.expect(errors.lastError() != null);
    }

    if (comptime std.process.can_spawn and config.enable_strings) {
        var cmd = if (config.is_ambient)
            try proc.run(&.{ "/bin/echo", "zhigh-proc-ok" })
        else
            try proc.run(alloc, io, &.{ "/bin/echo", "zhigh-proc-ok" });
        defer cmd.deinit();

        try std.testing.expect(cmd.ok());
        try std.testing.expectEqualStrings("zhigh-proc-ok\n", cmd.stdout.bytes());
    }
}
