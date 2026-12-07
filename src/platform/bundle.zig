//! Cross-platform Bundle, Asset & Sandbox Path Resolver (`src/platform/bundle.zig`).
//!
//! Resolves `assets/` paths on both iOS (`[[NSBundle mainBundle] resourcePath]/assets`) and
//! desktop (`assets/`), provides POSIX/C file I/O (avoiding Zig 0.17 `std.Io.Threaded` on `.ios`),
//! and resolves writable Documents storage roots across iOS, Android, and desktop.

const std = @import("std");
const builtin = @import("builtin");
const objc = @import("macos/objc.zig");
const fs_util = @import("fs_util.zig");

const c_stdio = struct {
    pub const FILE = opaque {};
    extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
    extern "c" fn fclose(stream: *FILE) c_int;
    extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *FILE) usize;
    extern "c" fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, stream: *FILE) usize;
    extern "c" fn fseek(stream: *FILE, offset: c_long, whence: c_int) c_int;
    extern "c" fn ftell(stream: *FILE) c_long;
};

var g_assets_root_buf: [1024]u8 = undefined;
var g_assets_root_len: usize = 0;

var g_docs_root_buf: [1024]u8 = undefined;
var g_docs_root_len: usize = 0;

var g_workspaces_root_buf: [1024]u8 = undefined;
var g_workspaces_root_len: usize = 0;

var g_active_ws_buf: [1024]u8 = undefined;

pub fn setAssetsRoot(root: []const u8) void {
    var resolved_buf: [1024]u8 = undefined;
    var tmp_buf: [1024]u8 = undefined;
    if (bufPrintZ(&tmp_buf, "{s}", .{root})) |z| {
        if (fs_util.realpath(z.ptr, &resolved_buf)) |rp| {
            const s = std.mem.span(rp);
            const copy_len = @min(s.len, g_assets_root_buf.len - 1);
            @memcpy(g_assets_root_buf[0..copy_len], s[0..copy_len]);
            g_assets_root_buf[copy_len] = 0;
            g_assets_root_len = copy_len;
            return;
        }
    } else |_| {}
    const copy_len = @min(root.len, g_assets_root_buf.len - 1);
    @memcpy(g_assets_root_buf[0..copy_len], root[0..copy_len]);
    g_assets_root_buf[copy_len] = 0;
    g_assets_root_len = copy_len;
}

pub fn setDocumentsRoot(root: []const u8) void {
    const copy_len = @min(root.len, g_docs_root_buf.len - 1);
    @memcpy(g_docs_root_buf[0..copy_len], root[0..copy_len]);
    g_docs_root_buf[copy_len] = 0;
    g_docs_root_len = copy_len;
    g_workspaces_root_len = 0;
}

pub fn setWorkspacesRoot(root: []const u8) void {
    const copy_len = @min(root.len, g_workspaces_root_buf.len - 1);
    @memcpy(g_workspaces_root_buf[0..copy_len], root[0..copy_len]);
    g_workspaces_root_buf[copy_len] = 0;
    g_workspaces_root_len = copy_len;
}

pub fn bufPrintZ(buf: []u8, comptime fmt_str: []const u8, args: anytype) ![:0]u8 {
    if (buf.len == 0) return error.NoSpaceLeft;
    const s = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt_str, args);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

pub fn fileExistsZ(path_z: [*:0]const u8) bool {
    return fs_util.pathExistsOnDisk(path_z);
}

pub fn fileExists(path: []const u8) bool {
    var buf: [1024]u8 = undefined;
    const z = bufPrintZ(&buf, "{s}", .{path}) catch return false;
    return fileExistsZ(z.ptr);
}

/// Returns the root `assets` directory without trailing slash.
pub fn getAssetsRoot() []const u8 {
    if (g_assets_root_len > 0) {
        return g_assets_root_buf[0..g_assets_root_len];
    }

    if (comptime (builtin.os.tag == .ios or builtin.os.tag == .macos)) {
        if (objc.objc_getClass("NSBundle")) |NSBundle| {
            if (objc.msgSend0(NSBundle, objc.id, "mainBundle")) |main_bundle| {
                if (objc.msgSend0(main_bundle, objc.id, "resourcePath")) |res_ns| {
                    const cstr_ptr = objc.msgSend0(res_ns, ?[*:0]const u8, "UTF8String");
                    if (cstr_ptr) |cstr| {
                        const slice = std.mem.span(cstr);
                        if (slice.len > 0) {
                            var probe_buf: [1024]u8 = undefined;
                            if (bufPrintZ(&probe_buf, "{s}/assets/icons/lightning_1024.png", .{slice})) |probe_z| {
                                if (fileExistsZ(probe_z.ptr)) {
                                    const root = std.fmt.bufPrint(&g_assets_root_buf, "{s}/assets", .{slice}) catch "assets";
                                    g_assets_root_len = root.len;
                                    return root;
                                }
                            } else |_| {}
                            if (bufPrintZ(&probe_buf, "{s}/assets", .{slice})) |probe_z| {
                                if (fs_util.isDirectoryOnDisk(probe_z.ptr)) {
                                    const root = std.fmt.bufPrint(&g_assets_root_buf, "{s}/assets", .{slice}) catch "assets";
                                    g_assets_root_len = root.len;
                                    return root;
                                }
                            } else |_| {}
                        }
                    }
                }
            }
        }
    }

    var parent_prefix: [128]u8 = undefined;
    var prefix_len: usize = 0;
    for (0..8) |_| {
        var probe_buf: [1024]u8 = undefined;
        var resolved_buf: [1024]u8 = undefined;
        const prefix = if (prefix_len == 0) "" else parent_prefix[0..prefix_len];
        if (bufPrintZ(&probe_buf, "{s}assets/icons/lightning_1024.png", .{prefix})) |probe_z| {
            if (fileExistsZ(probe_z.ptr)) {
                if (bufPrintZ(&probe_buf, "{s}assets", .{prefix})) |cand_z| {
                    if (fs_util.realpath(cand_z.ptr, &resolved_buf)) |rp| {
                        const abs_s = std.mem.span(rp);
                        const copy_len = @min(abs_s.len, g_assets_root_buf.len - 1);
                        @memcpy(g_assets_root_buf[0..copy_len], abs_s[0..copy_len]);
                        g_assets_root_buf[copy_len] = 0;
                        g_assets_root_len = copy_len;
                        return g_assets_root_buf[0..g_assets_root_len];
                    }
                } else |_| {}
            }
        } else |_| {}
        if (bufPrintZ(&probe_buf, "{s}assets/zig/lib/std/std.zig", .{prefix})) |probe_z| {
            if (fileExistsZ(probe_z.ptr)) {
                if (bufPrintZ(&probe_buf, "{s}assets", .{prefix})) |cand_z| {
                    if (fs_util.realpath(cand_z.ptr, &resolved_buf)) |rp| {
                        const abs_s = std.mem.span(rp);
                        const copy_len = @min(abs_s.len, g_assets_root_buf.len - 1);
                        @memcpy(g_assets_root_buf[0..copy_len], abs_s[0..copy_len]);
                        g_assets_root_buf[copy_len] = 0;
                        g_assets_root_len = copy_len;
                        return g_assets_root_buf[0..g_assets_root_len];
                    }
                } else |_| {}
            }
        } else |_| {}
        if (prefix_len + 3 <= parent_prefix.len) {
            @memcpy(parent_prefix[prefix_len .. prefix_len + 3], "../");
            prefix_len += 3;
        } else break;
    }

    const fallback = "assets";
    var fallback_buf: [1024]u8 = undefined;
    if (fs_util.realpath("assets", &fallback_buf)) |rp| {
        const abs_s = std.mem.span(rp);
        const copy_len = @min(abs_s.len, g_assets_root_buf.len - 1);
        @memcpy(g_assets_root_buf[0..copy_len], abs_s[0..copy_len]);
        g_assets_root_buf[copy_len] = 0;
        g_assets_root_len = copy_len;
    } else {
        @memcpy(g_assets_root_buf[0..fallback.len], fallback);
        g_assets_root_len = fallback.len;
    }
    return g_assets_root_buf[0..g_assets_root_len];
}

fn setCanonicalDocsRootFromZ(raw_z: [:0]const u8) []const u8 {
    var canon_buf: [4096]u8 = @splat(0);
    var chosen: []const u8 = if (fs_util.realpath(raw_z.ptr, &canon_buf)) |rp|
        std.mem.sliceTo(rp, 0)
    else
        raw_z;
    while (chosen.len > 1 and chosen[chosen.len - 1] == '/') {
        chosen = chosen[0 .. chosen.len - 1];
    }
    const n = @min(chosen.len, g_docs_root_buf.len - 1);
    if (n > 0) @memcpy(g_docs_root_buf[0..n], chosen[0..n]);
    g_docs_root_buf[n] = 0;
    g_docs_root_len = n;
    return g_docs_root_buf[0..g_docs_root_len];
}

/// Returns the writable Documents directory (`$HOME/Documents` on iOS, `$HOME/Library/Application Support/Lightning` on macOS).
pub fn getDocumentsRoot() []const u8 {
    if (g_docs_root_len > 0) {
        return g_docs_root_buf[0..g_docs_root_len];
    }

    var raw_buf: [4096]u8 = undefined;
    if (fs_util.getenv("HOME")) |home_z| {
        const home = std.mem.span(home_z);
        if (comptime builtin.os.tag == .ios) {
            const path = bufPrintZ(&raw_buf, "{s}/Documents", .{home}) catch "/tmp";
            _ = fs_util.mkdir(path.ptr, 0o755);
            return setCanonicalDocsRootFromZ(path);
        } else if (comptime builtin.os.tag == .macos) {
            var sup_buf: [1024]u8 = undefined;
            if (bufPrintZ(&sup_buf, "{s}/Library/Application Support", .{home})) |sup_z| {
                _ = fs_util.mkdir(sup_z.ptr, 0o755);
            } else |_| {}
            const path = bufPrintZ(&raw_buf, "{s}/Library/Application Support/Lightning", .{home}) catch "/tmp";
            _ = fs_util.mkdir(path.ptr, 0o755);
            return setCanonicalDocsRootFromZ(path);
        } else {
            if (bufPrintZ(&raw_buf, "{s}/.lightning", .{home})) |path| {
                _ = fs_util.mkdir(path.ptr, 0o755);
                return setCanonicalDocsRootFromZ(path);
            } else |_| {}
        }
    }

    const fallback = fs_util.tempDirPath();
    const fallback_z = bufPrintZ(&raw_buf, "{s}", .{fallback}) catch "/tmp";
    return setCanonicalDocsRootFromZ(fallback_z);
}

/// Returns `getDocumentsRoot()` on sandboxed mobile/web targets (where `$HOME` is read-only or
/// unexposed), or `$HOME` / `$USERPROFILE` on desktop platforms.
pub fn getUserHomeOrDocumentsRoot() []const u8 {
    if (comptime (builtin.os.tag == .ios or fs_util.is_android or fs_util.is_wasm)) {
        return getDocumentsRoot();
    }
    if (fs_util.getenv("HOME") orelse fs_util.getenv("USERPROFILE")) |home_z| {
        const home = std.mem.span(home_z);
        if (home.len > 0) return home;
    }
    return getDocumentsRoot();
}

/// Returns the app-private workspaces container (`<getDocumentsRoot()>/workspaces`), creating it if missing.
pub fn getWorkspacesRoot() []const u8 {
    if (g_workspaces_root_len > 0) {
        return g_workspaces_root_buf[0..g_workspaces_root_len];
    }

    const docs = getDocumentsRoot();
    var docs_z: [1024]u8 = undefined;
    if (bufPrintZ(&docs_z, "{s}", .{docs})) |dz| {
        _ = fs_util.mkdir(dz.ptr, 0o755);
    } else |_| {}

    const clean_docs = if (docs.len > 1 and docs[docs.len - 1] == '/') docs[0 .. docs.len - 1] else docs;
    const ws_path = bufPrintZ(&g_workspaces_root_buf, "{s}/workspaces", .{clean_docs}) catch "/tmp/workspaces";
    _ = fs_util.mkdir(ws_path.ptr, 0o755);
    g_workspaces_root_len = ws_path.len;
    return g_workspaces_root_buf[0..g_workspaces_root_len];
}

/// Ensures `<getWorkspacesRoot()>` has at least one active workspace directory (`lightning-starter` by default)
/// and returns its path.
pub fn ensureActiveMobileWorkspaceDir() []const u8 {
    const ws_root = getWorkspacesRoot();
    var root_z: [1024]u8 = undefined;
    const ws_root_z = bufPrintZ(&root_z, "{s}", .{ws_root}) catch return ws_root;

    var first_subdir: [256]u8 = undefined;
    var first_len: usize = 0;

    if (fs_util.opendir(ws_root_z.ptr)) |dirp| {
        defer _ = fs_util.closedir(dirp);
        while (fs_util.readdir(dirp)) |ent| {
            const name = fs_util.direntName(ent);
            if (name.len == 0 or name[0] == '.') continue;
            var cand_buf: [1024]u8 = undefined;
            const cand_z = bufPrintZ(&cand_buf, "{s}/{s}", .{ ws_root, name }) catch continue;
            const is_dir = (ent.d_type == fs_util.DT_DIR) or fs_util.isDirectoryOnDisk(cand_z.ptr);
            if (!is_dir) continue;
            if (std.mem.eql(u8, name, "lightning-starter")) {
                const res = bufPrintZ(&g_active_ws_buf, "{s}", .{cand_z}) catch return ws_root;
                return res;
            }
            if (first_len == 0 and name.len <= first_subdir.len) {
                @memcpy(first_subdir[0..name.len], name);
                first_len = name.len;
            }
        }
    }

    if (first_len > 0) {
        const res = bufPrintZ(&g_active_ws_buf, "{s}/{s}", .{ ws_root, first_subdir[0..first_len] }) catch return ws_root;
        return res;
    }

    const starter = bufPrintZ(&g_active_ws_buf, "{s}/lightning-starter", .{ws_root}) catch return ws_root;
    _ = fs_util.mkdir(starter.ptr, 0o755);
    return starter;
}

/// Resolves a relative path inside `assets/` (e.g. `icons/lightning_1024.png`).
pub fn resolveAssetPathZ(out_buf: *[1024]u8, rel_path: []const u8) ?[:0]const u8 {
    const root = getAssetsRoot();
    const clean_rel = if (std.mem.startsWith(u8, rel_path, "assets/"))
        rel_path["assets/".len..]
    else
        rel_path;
    return bufPrintZ(out_buf, "{s}/{s}", .{ root, clean_rel }) catch null;
}

/// Returns the bundled Zig library root (`<assets_root>/zig/lib`).
pub fn getBundledZigLibDir(buf: *[512]u8) []const u8 {
    const assets_root = getAssetsRoot();
    var probe_buf: [1024]u8 = undefined;
    var resolved_buf: [1024]u8 = undefined;
    if (bufPrintZ(&probe_buf, "{s}/zig/lib/std/std.zig", .{assets_root})) |probe_z| {
        if (fileExistsZ(probe_z.ptr)) {
            if (bufPrintZ(&probe_buf, "{s}/zig/lib", .{assets_root})) |dir_z| {
                if (fs_util.realpath(dir_z.ptr, &resolved_buf)) |rp| {
                    const abs_dir = std.mem.span(rp);
                    return std.fmt.bufPrint(buf, "{s}", .{abs_dir}) catch "assets/zig/lib";
                }
            } else |_| {}
        }
    } else |_| {}

    var parent_prefix: [128]u8 = undefined;
    var prefix_len: usize = 0;
    for (0..8) |_| {
        const prefix = if (prefix_len == 0) "" else parent_prefix[0..prefix_len];
        if (bufPrintZ(&probe_buf, "{s}assets/zig/lib/std/std.zig", .{prefix})) |probe_z| {
            if (fileExistsZ(probe_z.ptr)) {
                if (bufPrintZ(&probe_buf, "{s}assets/zig/lib", .{prefix})) |dir_z| {
                    if (fs_util.realpath(dir_z.ptr, &resolved_buf)) |rp| {
                        const abs_dir = std.mem.span(rp);
                        return std.fmt.bufPrint(buf, "{s}", .{abs_dir}) catch "assets/zig/lib";
                    }
                } else |_| {}
            }
        } else |_| {}
        if (prefix_len + 3 <= parent_prefix.len) {
            @memcpy(parent_prefix[prefix_len .. prefix_len + 3], "../");
            prefix_len += 3;
        } else break;
    }

    return std.fmt.bufPrint(buf, "{s}/zig/lib", .{assets_root}) catch "assets/zig/lib";
}

/// Reads an entire file into a caller-owned slice using C `fopen`/`fread`.
pub fn readFileAllocZ(allocator: std.mem.Allocator, path_z: [*:0]const u8) ![]u8 {
    const fp = c_stdio.fopen(path_z, "rb") orelse return error.FileNotFound;
    defer _ = c_stdio.fclose(fp);

    if (c_stdio.fseek(fp, 0, 2) != 0) return error.ReadFailed; // SEEK_END = 2
    const len_long = c_stdio.ftell(fp);
    if (len_long < 0) return error.ReadFailed;
    if (c_stdio.fseek(fp, 0, 0) != 0) return error.ReadFailed; // SEEK_SET = 0

    const size: usize = @intCast(len_long);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);

    if (size > 0) {
        const n = c_stdio.fread(buf.ptr, 1, size, fp);
        if (n != size) return error.ReadFailed;
    }
    return buf;
}

pub fn readAssetAlloc(allocator: std.mem.Allocator, rel_path: []const u8) ![]u8 {
    var path_buf: [1024]u8 = undefined;
    const z = resolveAssetPathZ(&path_buf, rel_path) orelse return error.InvalidPath;
    return readFileAllocZ(allocator, z.ptr);
}

pub fn writeFileZ(path_z: [*:0]const u8, data: []const u8) !void {
    const fp = c_stdio.fopen(path_z, "wb") orelse return error.OpenFailed;
    defer _ = c_stdio.fclose(fp);
    if (data.len > 0) {
        const written = c_stdio.fwrite(data.ptr, 1, data.len, fp);
        if (written != data.len) return error.WriteFailed;
    }
}

test "bundle: getAssetsRoot and resolveAssetPathZ" {
    const root = getAssetsRoot();
    try std.testing.expect(root.len > 0);

    var path_buf: [1024]u8 = undefined;
    const asset_z = resolveAssetPathZ(&path_buf, "example.txt").?;
    try std.testing.expect(std.mem.endsWith(u8, asset_z, "/example.txt"));
}

test "bundle: getWorkspacesRoot and ensureActiveMobileWorkspaceDir" {
    var prev_docs_buf: [1024]u8 = undefined;
    const prev_docs_len = g_docs_root_len;
    if (prev_docs_len > 0) @memcpy(prev_docs_buf[0..prev_docs_len], g_docs_root_buf[0..prev_docs_len]);
    var prev_ws_buf: [1024]u8 = undefined;
    const prev_ws_len = g_workspaces_root_len;
    if (prev_ws_len > 0) @memcpy(prev_ws_buf[0..prev_ws_len], g_workspaces_root_buf[0..prev_ws_len]);
    defer {
        g_docs_root_len = prev_docs_len;
        if (prev_docs_len > 0) {
            @memcpy(g_docs_root_buf[0..prev_docs_len], prev_docs_buf[0..prev_docs_len]);
            g_docs_root_buf[prev_docs_len] = 0;
        }
        g_workspaces_root_len = prev_ws_len;
        if (prev_ws_len > 0) {
            @memcpy(g_workspaces_root_buf[0..prev_ws_len], prev_ws_buf[0..prev_ws_len]);
            g_workspaces_root_buf[prev_ws_len] = 0;
        }
    }

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var abs_buf: [512]u8 = undefined;
    const abs_path = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &abs_buf);
    const tmp_docs = abs_buf[0..abs_path];

    setDocumentsRoot(tmp_docs);
    const ws_root = getWorkspacesRoot();
    try std.testing.expect(std.mem.endsWith(u8, ws_root, "/workspaces"));
    try std.testing.expect(fs_util.isDirectoryOnDisk(@ptrCast(ws_root.ptr)));

    const starter = ensureActiveMobileWorkspaceDir();
    try std.testing.expect(std.mem.endsWith(u8, starter, "/workspaces/lightning-starter"));
    try std.testing.expect(fs_util.isDirectoryOnDisk(@ptrCast(starter.ptr)));
}

test "bundle: getBundledZigLibDir" {
    var lib_buf: [512]u8 = undefined;
    const lib_dir = getBundledZigLibDir(&lib_buf);
    try std.testing.expect(lib_dir.len > 0);
    try std.testing.expect(std.mem.endsWith(u8, lib_dir, "assets/zig/lib"));
}

/// Resolves a sprite image ID (e.g. `"Power/Top Header/power sKOre"`), checking `.webp` then `.png`,
/// `" v2"` / `"_v2"` aliases, and common case variants for the leaf filename on case-sensitive volumes.
pub fn resolveSpriteImageZ(out_buf: *[1024]u8, sprite_id: []const u8) ?[:0]const u8 {
    const root = getAssetsRoot();
    const exts = [_][]const u8{ ".webp", ".png" };

    for (exts) |ext| {
        if (bufPrintZ(out_buf, "{s}/images/{s}{s}", .{ root, sprite_id, ext })) |z| {
            if (fileExistsZ(z.ptr)) return z;
        } else |_| {}
    }

    if (std.mem.endsWith(u8, sprite_id, " v2")) {
        const base = sprite_id[0 .. sprite_id.len - 3];
        for (exts) |ext| {
            if (bufPrintZ(out_buf, "{s}/images/{s}{s}", .{ root, base, ext })) |z| {
                if (fileExistsZ(z.ptr)) return z;
            } else |_| {}
        }
    }
    for (exts) |ext| {
        if (bufPrintZ(out_buf, "{s}/images/{s}_v2{s}", .{ root, sprite_id, ext })) |z| {
            if (fileExistsZ(z.ptr)) return z;
        } else |_| {}
    }

    if (std.mem.lastIndexOfScalar(u8, sprite_id, '/')) |slash_idx| {
        const dir_part = sprite_id[0..slash_idx];
        const leaf = sprite_id[slash_idx + 1 ..];
        if (leaf.len > 0 and leaf.len < 128) {
            var lower_leaf: [128]u8 = undefined;
            var upper_leaf: [128]u8 = undefined;
            var title_leaf: [128]u8 = undefined;
            for (leaf, 0..) |ch, i| {
                lower_leaf[i] = std.ascii.toLower(ch);
                upper_leaf[i] = std.ascii.toUpper(ch);
                title_leaf[i] = if (i == 0) std.ascii.toUpper(ch) else std.ascii.toLower(ch);
            }
            const variants = [_][]const u8{
                lower_leaf[0..leaf.len],
                upper_leaf[0..leaf.len],
                title_leaf[0..leaf.len],
            };
            for (variants) |v| {
                for (exts) |ext| {
                    if (bufPrintZ(out_buf, "{s}/images/{s}/{s}{s}", .{ root, dir_part, v, ext })) |z| {
                        if (fileExistsZ(z.ptr)) return z;
                    } else |_| {}
                }
            }
        }
    }

    return null;
}

test "bundle: getUserHomeOrDocumentsRoot returns valid non-empty path" {
    const home_root = getUserHomeOrDocumentsRoot();
    try std.testing.expect(home_root.len > 0);
    try std.testing.expect(fs_util.isDirectoryOnDisk(@ptrCast(home_root.ptr)) or home_root[0] == '/');
}
