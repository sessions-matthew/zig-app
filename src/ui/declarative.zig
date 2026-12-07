//! Declarative Arena-Allocated Flex UI Layer (`src/ui/declarative.zig`).
//!
//! Provides a zero-heap-allocation, two-phase-safe declarative `View(Action)` API on top of
//! `ui.Context`. Elements are bump-allocated in `uic.arena` (reset in O(1) each frame), solved
//! via a two-pass `measure` -> `arrange` flex layout engine, and rendered through `ui.Context`
//! across both native macOS and Skia backends.

const std = @import("std");
const graphics = @import("graphics");
const layout = @import("layout.zig");
const ui_root = @import("root.zig");

const Color = graphics.Color;
const Rect = graphics.Rect;
const RectData = graphics.RectData;
const Padding = layout.Padding;
const BorderEdges = layout.BorderEdges;
const Context = ui_root.Context;
const ButtonVariant = ui_root.ButtonVariant;
const BannerSeverity = ui_root.BannerSeverity;

threadlocal var tls_frame_arena: ?std.mem.Allocator = null;

pub fn setFrameArena(arena: ?std.mem.Allocator) void {
    tls_frame_arena = arena;
}

pub fn currentFrameArena() std.mem.Allocator {
    return tls_frame_arena orelse @panic("Declarative UI `.call(...)` / `.col(...)` requires an active frame arena (call inside ui.Context beginPass..endPass or setFrameArena)");
}

fn dupeWithFrameArena(comptime T: type, items: []const T) []const T {
    if (items.len == 0) return &.{};
    if (tls_frame_arena) |arena| {
        return arena.dupe(T, items) catch items;
    }
    return items;
}

pub const FlexSize = union(enum) {
    fit,
    px: f32,
    flex: f32,

    pub const fill: FlexSize = .{ .flex = 1.0 };

    pub fn pixels(v: f32) FlexSize {
        return .{ .px = v };
    }

    pub fn weight(v: f32) FlexSize {
        return .{ .flex = v };
    }
};

pub const ElideMode = enum(u8) {
    none,
    right,
    left,
};

const SliceSlot = struct {
    rel_off: u32,
    len: u32,
};

fn isByteSliceType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8 and p.attrs.@"const",
            .one => p.attrs.@"const" and switch (@typeInfo(p.child)) {
                .array => |arr| arr.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

/// Returns `true` when `T` contains no raw pointers/slices that could dangle across frames.
pub fn isPointerFreeValue(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum", .comptime_int, .comptime_float => true,
        .array => |a| isPointerFreeValue(a.child),
        .optional => |o| isPointerFreeValue(o.child),
        .@"struct" => |s| blk: {
            inline for (s.field_types) |ft| {
                if (!isPointerFreeValue(ft)) break :blk false;
            }
            break :blk true;
        },
        .@"union" => |u| blk: {
            inline for (u.field_types) |ft| {
                if (!isPointerFreeValue(ft)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

/// Returns `true` when `T` is safe to capture in a deferred `CommandQueue` callback:
/// a pointer-free value, a `[]const u8` / string literal (auto-copied), an optional of a safe
/// capture, or a struct/tuple (including a capturing lambda's `__env`) whose fields are all safe.
pub fn isSafeCapture(comptime T: type) bool {
    if (isByteSliceType(T) or isPointerFreeValue(T)) return true;
    return switch (@typeInfo(T)) {
        .optional => |o| isSafeCapture(o.child),
        .@"struct" => |s| blk: {
            inline for (s.field_types) |ft| {
                if (!isSafeCapture(ft)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn PackedType(comptime T: type) type {
    if (isByteSliceType(T)) return SliceSlot;
    if (isPointerFreeValue(T)) return T;
    return switch (@typeInfo(T)) {
        .optional => |o| ?PackedType(o.child),
        .@"struct" => |s| blk: {
            var ptypes: [s.field_types.len]type = undefined;
            for (s.field_types, 0..) |ft, i| ptypes[i] = PackedType(ft);
            break :blk @Tuple(&ptypes);
        },
        else => unreachable,
    };
}

fn UnpackedFieldType(comptime T: type) type {
    return if (isByteSliceType(T)) []const u8 else T;
}

fn asByteSlice(val: anytype) []const u8 {
    const T = @TypeOf(val);
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => val,
            .one => val[0..],
            else => unreachable,
        },
        else => unreachable,
    };
}

fn byteSliceSentinel(comptime T: type) ?u8 {
    const p = @typeInfo(T).pointer;
    return switch (p.size) {
        .slice => p.sentinel(),
        .one => @typeInfo(p.child).array.sentinel(),
        else => null,
    };
}

fn extraBytesFor(comptime T: type, val: T) usize {
    if (comptime isByteSliceType(T)) {
        const s = asByteSlice(val);
        return s.len + (if (comptime byteSliceSentinel(T) != null) @as(usize, 1) else 0);
    }
    if (comptime isPointerFreeValue(T)) return 0;
    return switch (@typeInfo(T)) {
        .optional => |o| if (val) |v| extraBytesFor(o.child, v) else 0,
        .@"struct" => |s| blk: {
            var sum: usize = 0;
            inline for (s.field_names, s.field_types) |fname, ft| {
                sum += extraBytesFor(ft, @field(val, fname));
            }
            break :blk sum;
        },
        else => 0,
    };
}

fn packValue(comptime T: type, val: T, buf: []u8, write_off: *usize) PackedType(T) {
    if (comptime isByteSliceType(T)) {
        const s = asByteSlice(val);
        const off = write_off.*;
        if (s.len > 0) @memcpy(buf[off .. off + s.len], s);
        if (comptime byteSliceSentinel(T)) |sv| {
            buf[off + s.len] = sv;
            write_off.* += s.len + 1;
        } else {
            write_off.* += s.len;
        }
        return .{ .rel_off = @intCast(off), .len = @intCast(s.len) };
    }
    if (comptime isPointerFreeValue(T)) return val;
    return switch (@typeInfo(T)) {
        .optional => |o| if (val) |v| packValue(o.child, v, buf, write_off) else null,
        .@"struct" => |s| blk: {
            var out: PackedType(T) = undefined;
            inline for (s.field_names, s.field_types, 0..) |fname, ft, i| {
                out[i] = packValue(ft, @field(val, fname), buf, write_off);
            }
            break :blk out;
        },
        else => unreachable,
    };
}

fn unpackValue(comptime T: type, packed_val: PackedType(T), base: [*]const u8) T {
    if (comptime isByteSliceType(T)) {
        const p = @typeInfo(T).pointer;
        const sl = packed_val;
        return switch (p.size) {
            .slice => if (comptime p.sentinel()) |sv|
                base[sl.rel_off .. sl.rel_off + sl.len :sv]
            else
                base[sl.rel_off .. sl.rel_off + sl.len],
            .one => @ptrCast(base + sl.rel_off),
            else => unreachable,
        };
    }
    if (comptime isPointerFreeValue(T)) return packed_val;
    return switch (@typeInfo(T)) {
        .optional => |o| if (packed_val) |pv| unpackValue(o.child, pv, base) else null,
        .@"struct" => |s| blk: {
            var out: T = undefined;
            inline for (s.field_names, s.field_types, 0..) |fname, ft, i| {
                @field(out, fname) = unpackValue(ft, packed_val[i], base);
            }
            break :blk out;
        },
        else => unreachable,
    };
}

fn invokeCallable(comptime f: anytype, args: anytype) void {
    const T = @TypeOf(f);
    if (comptime T == type) {
        if (@hasDecl(f, "_")) {
            _ = @call(.auto, f._, args);
            return;
        }
    }
    switch (@typeInfo(T)) {
        .@"fn", .pointer => _ = @call(.auto, f, args),
        .@"struct" => {
            if (@hasDecl(T, "_")) {
                _ = @call(.auto, T._, args);
            } else if (@hasDecl(T, "call")) {
                _ = @call(.auto, T.call, .{&f} ++ args);
            } else {
                @compileError("Callable struct must declare `pub fn _` or `pub fn call`");
            }
        },
        else => @compileError("Expected function or lambda"),
    }
}

/// Type-erased, zero-heap-per-frame deferred callback queue.
/// Views bind value-copied captures + a function/lambda into `uic.arena` (`Callback`),
/// clicks copy the payload bytes into `CommandQueue.bytes`, and `drain(ctx)` runs them
/// synchronously between frames on the UI thread with zero central Action coupling.
pub fn CommandQueue(comptime Ctx: type) type {
    return struct {
        const Self = @This();
        pub const ContextType = Ctx;

        pub const Callback = struct {
            pub const is_deferred_callback = true;
            pub const QueueContext = Ctx;

            exec: *const fn (payload: *const anyopaque, ctx: Ctx) void,
            payload: []const u8 = &.{},
            align_bytes: u16 = 1,

            /// Decl-literal shorthand using the active frame arena: `.on_click = .call(ctx => ...)`.
            pub fn call(func: anytype) Callback {
                return Self.bindLambda(currentFrameArena(), func);
            }

            /// Decl-literal shorthand with explicit captures: `.on_click = .on(cap, (c, ctx) => ...)`.
            pub fn on(captures: anytype, comptime func: anytype) Callback {
                return Self.bind(currentFrameArena(), captures, func);
            }
        };

        const Entry = struct {
            exec: *const fn (payload: *const anyopaque, ctx: Ctx) void,
            offset: u32,
        };

        entries: std.ArrayListUnmanaged(Entry) = .empty,
        bytes: std.ArrayListUnmanaged(u8) = .empty,

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.entries.deinit(allocator);
            self.bytes.deinit(allocator);
        }

        pub fn clear(self: *Self) void {
            self.entries.clearRetainingCapacity();
            self.bytes.clearRetainingCapacity();
        }

        pub fn hasPending(self: *const Self) bool {
            return self.entries.items.len > 0;
        }

        pub fn push(self: *Self, allocator: std.mem.Allocator, cb: Callback) void {
            var off: usize = self.bytes.items.len;
            if (cb.payload.len > 0) {
                const al: usize = @max(1, @as(usize, cb.align_bytes));
                const aligned = std.mem.alignForward(usize, off, al);
                if (aligned > off) {
                    self.bytes.appendNTimes(allocator, 0, aligned - off) catch return;
                    off = aligned;
                }
                self.bytes.appendSlice(allocator, cb.payload) catch return;
            }
            self.entries.append(allocator, .{
                .exec = cb.exec,
                .offset = @intCast(off),
            }) catch return;
        }

        pub fn drain(self: *Self, ctx: Ctx) void {
            if (self.entries.items.len == 0) return;
            const base_ptr = self.bytes.items.ptr;
            for (self.entries.items) |e| {
                const payload_ptr: *const anyopaque = if (self.bytes.items.len > 0)
                    @ptrCast(base_ptr + e.offset)
                else
                    @ptrCast(&self.entries);
                e.exec(payload_ptr, ctx);
            }
            self.clear();
        }

        /// Builds a value-captured `Callback` in `arena` from `captures` (a tuple `.{a, b}`,
        /// empty tuple `.{}`, `[]const u8` string, or POD value) and a Zig function or `0.17.0+zhigh` lambda.
        /// Rejects raw pointers at compile time and auto-copies `[]const u8` slices into the queue buffer.
        pub fn bind(arena: std.mem.Allocator, captures: anytype, comptime func: anytype) Callback {
            const Cap = @TypeOf(captures);
            const ti = @typeInfo(Cap);
            const is_empty = (Cap == void) or (ti == .@"struct" and ti.@"struct".is_tuple and ti.@"struct".field_types.len == 0);

            if (comptime is_empty) {
                const Adapter = struct {
                    fn call(_: *const anyopaque, ctx: Ctx) void {
                        invokeCallable(func, .{ctx});
                    }
                };
                return .{ .exec = Adapter.call };
            }

            comptime {
                if (!isSafeCapture(Cap)) {
                    @compileError("Deferred callback capture '" ++ @typeName(Cap) ++ "' contains raw pointers or unsupported slices that may dangle across frames; capture a POD value, []const u8, InlineString, Handle, or index instead.");
                }
            }

            const is_tuple = (ti == .@"struct" and ti.@"struct".is_tuple);

            if (comptime is_byte_slice: {
                break :is_byte_slice isByteSliceType(Cap);
            }) {
                const s = asByteSlice(captures);
                const total = @sizeOf(SliceSlot) + s.len;
                const buf = arena.alloc(u8, total) catch return noopCallback();
                const hdr: *SliceSlot = @ptrCast(@alignCast(buf.ptr));
                hdr.* = .{ .rel_off = @sizeOf(SliceSlot), .len = @intCast(s.len) };
                if (s.len > 0) @memcpy(buf[@sizeOf(SliceSlot) .. @sizeOf(SliceSlot) + s.len], s);
                const Adapter = struct {
                    fn call(raw: *const anyopaque, ctx: Ctx) void {
                        const base: [*]const u8 = @ptrCast(raw);
                        const slot: *const SliceSlot = @ptrCast(@alignCast(raw));
                        const str = base[slot.rel_off .. slot.rel_off + slot.len];
                        invokeCallable(func, .{ str, ctx });
                    }
                };
                return .{ .exec = Adapter.call, .payload = buf, .align_bytes = @intCast(@alignOf(SliceSlot)) };
            }

            if (comptime !is_tuple) {
                const ptr = arena.create(Cap) catch return noopCallback();
                ptr.* = captures;
                const Adapter = struct {
                    fn call(raw: *const anyopaque, ctx: Ctx) void {
                        const cap: *const Cap = @ptrCast(@alignCast(raw));
                        invokeCallable(func, .{ cap.*, ctx });
                    }
                };
                return .{
                    .exec = Adapter.call,
                    .payload = std.mem.asBytes(ptr),
                    .align_bytes = @intCast(@alignOf(Cap)),
                };
            }

            // Tuple capture: pack POD fields inline and deep-copy any `[]const u8` fields after the header.
            const field_types = ti.@"struct".field_types;
            const PackedTuple = PackedType(Cap);
            const UnpackedTuple = comptime blk: {
                var utypes: [field_types.len]type = undefined;
                for (field_types, 0..) |ft, i| utypes[i] = UnpackedFieldType(ft);
                break :blk @Tuple(&utypes);
            };

            const extra_bytes = extraBytesFor(Cap, captures);
            const total = @sizeOf(PackedTuple) + extra_bytes;
            const buf = arena.alloc(u8, total) catch return noopCallback();
            var write_off: usize = @sizeOf(PackedTuple);
            const packed_val = packValue(Cap, captures, buf, &write_off);
            if (@sizeOf(PackedTuple) > 0) {
                @memcpy(buf[0..@sizeOf(PackedTuple)], std.mem.asBytes(&packed_val));
            }

            const Adapter = struct {
                fn call(raw: *const anyopaque, ctx: Ctx) void {
                    const base: [*]const u8 = @ptrCast(raw);
                    var p: PackedTuple = undefined;
                    if (@sizeOf(PackedTuple) > 0) {
                        @memcpy(std.mem.asBytes(&p), base[0..@sizeOf(PackedTuple)]);
                    }
                    var unpacked: UnpackedTuple = undefined;
                    inline for (field_types, 0..) |ft, i| {
                        if (comptime isByteSliceType(ft)) {
                            const sl = p[i];
                            unpacked[i] = base[sl.rel_off .. sl.rel_off + sl.len];
                        } else {
                            unpacked[i] = unpackValue(ft, p[i], base);
                        }
                    }
                    invokeCallable(func, unpacked ++ .{ctx});
                }
            };
            return .{
                .exec = Adapter.call,
                .payload = buf,
                .align_bytes = @intCast(@max(1, @alignOf(PackedTuple))),
            };
        }

        /// Builds a value-captured `Callback` from a zero-capture or implicitly-capturing
        /// `0.17.0+zhigh` lambda (`ctx => ...`), function, or callable struct.
        /// Comptime-rejects raw pointers and mutable `var` captures, and deep-copies any captured
        /// `[]const u8` / string literals inside the lambda's `__env` into the queue buffer.
        pub fn bindLambda(arena: std.mem.Allocator, func: anytype) Callback {
            const F = @TypeOf(func);
            const ti = @typeInfo(F);
            switch (ti) {
                .@"fn" => {
                    const Adapter = struct {
                        fn call(_: *const anyopaque, ctx: Ctx) void {
                            _ = @call(.auto, func, .{ctx});
                        }
                    };
                    return .{ .exec = Adapter.call };
                },
                .pointer => {
                    const ptr = arena.create(F) catch return noopCallback();
                    ptr.* = func;
                    const Adapter = struct {
                        fn call(raw: *const anyopaque, ctx: Ctx) void {
                            var fp: F = undefined;
                            const base: [*]const u8 = @ptrCast(raw);
                            @memcpy(std.mem.asBytes(&fp), base[0..@sizeOf(F)]);
                            _ = @call(.auto, fp, .{ctx});
                        }
                    };
                    return .{
                        .exec = Adapter.call,
                        .payload = std.mem.asBytes(ptr),
                        .align_bytes = @intCast(@alignOf(F)),
                    };
                },
                .@"struct" => |s| {
                    comptime {
                        if (!@hasDecl(F, "call") and !@hasDecl(F, "_")) {
                            @compileError("Callable struct must declare `pub fn call` or `pub fn _`");
                        }
                    }
                    if (comptime s.field_types.len == 0) {
                        const Adapter = struct {
                            fn call(_: *const anyopaque, ctx: Ctx) void {
                                if (@hasDecl(F, "_")) {
                                    _ = @call(.auto, F._, .{ctx});
                                } else {
                                    const f: F = .{};
                                    _ = @call(.auto, F.call, .{ &f, ctx });
                                }
                            }
                        };
                        return .{ .exec = Adapter.call };
                    }
                    comptime {
                        if (!isSafeCapture(F)) {
                            @compileError("Deferred lambda capture '" ++ @typeName(F) ++ "' contains raw pointers or mutable `var` captures that may dangle across frames; capture a `const` POD value, `[]const u8`, `InlineString`, `Handle`, or index instead.");
                        }
                    }
                    const Packed = PackedType(F);
                    const extra_bytes = extraBytesFor(F, func);
                    const total = @sizeOf(Packed) + extra_bytes;
                    const buf = arena.alloc(u8, total) catch return noopCallback();
                    var write_off: usize = @sizeOf(Packed);
                    const packed_val = packValue(F, func, buf, &write_off);
                    if (@sizeOf(Packed) > 0) {
                        @memcpy(buf[0..@sizeOf(Packed)], std.mem.asBytes(&packed_val));
                    }
                    const Adapter = struct {
                        fn call(raw: *const anyopaque, ctx: Ctx) void {
                            const base: [*]const u8 = @ptrCast(raw);
                            var p: Packed = undefined;
                            if (@sizeOf(Packed) > 0) {
                                @memcpy(std.mem.asBytes(&p), base[0..@sizeOf(Packed)]);
                            }
                            const f = unpackValue(F, p, base);
                            _ = @call(.auto, F.call, .{ &f, ctx });
                        }
                    };
                    return .{
                        .exec = Adapter.call,
                        .payload = buf,
                        .align_bytes = @intCast(@max(1, @alignOf(Packed))),
                    };
                },
                else => @compileError("Expected function or lambda"),
            }
        }

        fn noopCallback() Callback {
            const Noop = struct {
                fn call(_: *const anyopaque, _: Ctx) void {}
            };
            return .{ .exec = Noop.call };
        }
    };
}

pub fn View(comptime Action: type) type {
    return struct {
        const Self = @This();

        pub const ActionSink = struct {
            ctx: *anyopaque,
            pushFn: *const fn (ctx: *anyopaque, action: Action) void,

            pub fn push(self: ActionSink, action: Action) void {
                self.pushFn(self.ctx, action);
            }

            pub fn fromQueue(comptime QueueType: type, q: *QueueType) ActionSink {
                const Adapter = struct {
                    fn call(ptr: *anyopaque, act: Action) void {
                        const queue: *QueueType = @ptrCast(@alignCast(ptr));
                        queue.push(act);
                    }
                };
                return .{ .ctx = @ptrCast(q), .pushFn = Adapter.call };
            }
        };

        pub const CustomDrawFn = *const fn (uic: *Context, rect: RectData, user_ctx: *anyopaque, sink: ActionSink) void;

        pub const ContainerOpts = struct {
            id: []const u8 = "",
            w: FlexSize = .fill,
            h: FlexSize = .fit,
            padding: Padding = Padding.all(0),
            gap: f32 = 0.0,
            bg_color: u32 = Color.transparent,
            hover_bg: ?u32 = null,
            border_color: u32 = Color.transparent,
            border_width: f32 = 0.0,
            border_edges: BorderEdges = BorderEdges.all,
            corner_radius: f32 = 0.0,
            on_click: ?Action = null,
            on_right_click: ?Action = null,
        };

        pub const ScrollOpts = struct {
            id: []const u8,
            w: FlexSize = .fill,
            h: FlexSize = .fill,
            padding: Padding = Padding.xy(4, 2),
            gap: f32 = 2.0,
            bg_color: u32 = Color.transparent,
        };

        pub const TextOpts = struct {
            w: FlexSize = .fit,
            h: FlexSize = .fit,
            color: ?u32 = null,
            mono: bool = false,
            font_size: ?f32 = null,
            elide: ElideMode = .right,
            max_w: ?f32 = null,
        };

        pub const BtnOpts = struct {
            w: FlexSize = .fit,
            h: f32 = 28.0,
            variant: ButtonVariant = .secondary,
            compact: bool = false,
            on_click: ?Action = null,
        };

        pub const TextFieldOpts = struct {
            w: FlexSize = .fill,
            h: f32 = 24.0,
            placeholder: []const u8 = "",
            on_submit: ?Action = null,
            on_change: ?Action = null,
        };

        const TextFieldRunFn = *const fn (
            uic: *Context,
            buf_ptr: *anyopaque,
            id: []const u8,
            placeholder: []const u8,
            h: f32,
        ) ui_root.TextFieldResult;

        pub const SashOpts = struct {
            id: []const u8,
            vertical: bool = true,
            value: *f32,
            min: f32,
            max: f32,
            anchor: ?f32 = null,
            invert_drag: bool = false,
        };

        pub const SearchPillOpts = struct {
            id: []const u8,
            text: []const u8,
            w: FlexSize = .{ .px = 320.0 },
            h: f32 = 24.0,
            active: bool = false,
            on_click: ?Action = null,
            on_right_click: ?Action = null,
        };

        pub const CollapsibleOpts = struct {
            label: []const u8,
            badge: []const u8 = "",
            expanded: *bool,
            scroll_id: []const u8 = "",
            max_body_h: f32 = 200.0,
            gap: f32 = 1.0,
        };

        pub const CustomOpts = struct {
            w: FlexSize = .fill,
            h: FlexSize = .{ .px = 26.0 },
            user_ctx: *anyopaque,
            draw: CustomDrawFn,
        };

        pub const NodeKind = union(enum) {
            empty,
            col: struct { opts: ContainerOpts, children: []const Element },
            row: struct { opts: ContainerOpts, children: []const Element },
            scroll: struct { opts: ScrollOpts, children: []const Element },
            collapsible: struct { opts: CollapsibleOpts, children: []const Element },
            text: struct { value: []const u8, opts: TextOpts },
            btn: struct { label: []const u8, opts: BtnOpts },
            text_field: struct { id: []const u8, buf_ptr: *anyopaque, run: TextFieldRunFn, opts: TextFieldOpts },
            sash: SashOpts,
            search_pill: SearchPillOpts,
            banner: struct { text: []const u8, severity: BannerSeverity },
            spacer: struct { w: FlexSize, h: FlexSize },
            divider,
            custom: CustomOpts,
        };

        pub const Element = struct {
            kind: NodeKind = .empty,

            pub fn widthSpec(self: Element) FlexSize {
                return switch (self.kind) {
                    .empty, .divider => .fill,
                    .col => |c| c.opts.w,
                    .row => |r| r.opts.w,
                    .scroll => |s| s.opts.w,
                    .collapsible => .fill,
                    .text => |t| t.opts.w,
                    .btn => |b| b.opts.w,
                    .text_field => |tf| tf.opts.w,
                    .sash => |s| if (s.vertical) .{ .px = 5.0 } else .fill,
                    .search_pill => |sp| sp.w,
                    .banner => .fill,
                    .spacer => |sp| sp.w,
                    .custom => |cu| cu.w,
                };
            }

            pub fn heightSpec(self: Element) FlexSize {
                return switch (self.kind) {
                    .empty => .{ .px = 0.0 },
                    .divider => .{ .px = 1.0 },
                    .col => |c| c.opts.h,
                    .row => |r| r.opts.h,
                    .scroll => |s| s.opts.h,
                    .collapsible => .fit,
                    .text => |t| t.opts.h,
                    .btn => |b| .{ .px = b.opts.h },
                    .text_field => |tf| .{ .px = tf.opts.h },
                    .sash => |s| if (s.vertical) .fill else .{ .px = 5.0 },
                    .search_pill => |sp| .{ .px = sp.h },
                    .banner => .fit,
                    .spacer => |sp| sp.h,
                    .custom => |cu| cu.h,
                };
            }

            // Decl-literal element constructors (`.col(...)`, `.row(...)`, `.btn(...)`, `.spacer()`, ...).
            // Container constructors automatically dupe child slices into the active frame arena.
            pub fn empty() Element {
                return .{ .kind = .empty };
            }
            pub fn col(opts: ContainerOpts, children: []const Element) Element {
                return .{ .kind = .{ .col = .{ .opts = opts, .children = dupeWithFrameArena(Element, children) } } };
            }
            pub fn row(opts: ContainerOpts, children: []const Element) Element {
                return .{ .kind = .{ .row = .{ .opts = opts, .children = dupeWithFrameArena(Element, children) } } };
            }
            pub fn scroll(opts: ScrollOpts, children: []const Element) Element {
                return .{ .kind = .{ .scroll = .{ .opts = opts, .children = dupeWithFrameArena(Element, children) } } };
            }
            pub fn collapsible(opts: CollapsibleOpts, children: []const Element) Element {
                return .{ .kind = .{ .collapsible = .{ .opts = opts, .children = dupeWithFrameArena(Element, children) } } };
            }
            pub fn text(value: []const u8, opts: TextOpts) Element {
                return .{ .kind = .{ .text = .{ .value = value, .opts = opts } } };
            }
            pub fn btn(label: []const u8, opts: BtnOpts) Element {
                return .{ .kind = .{ .btn = .{ .label = label, .opts = opts } } };
            }
            pub fn textField(id: []const u8, buf_ptr: anytype, opts: TextFieldOpts) Element {
                return Self.textField(id, buf_ptr, opts);
            }
            pub fn textArea(id: []const u8, buf_ptr: anytype, opts: TextFieldOpts) Element {
                return Self.textArea(id, buf_ptr, opts);
            }
            pub fn sash(opts: SashOpts) Element {
                return .{ .kind = .{ .sash = opts } };
            }
            pub fn searchPill(opts: SearchPillOpts) Element {
                return .{ .kind = .{ .search_pill = opts } };
            }
            pub fn banner(msg: []const u8, severity: BannerSeverity) Element {
                if (msg.len == 0) return Element.empty();
                return .{ .kind = .{ .banner = .{ .text = msg, .severity = severity } } };
            }
            pub fn spacer() Element {
                return .{ .kind = .{ .spacer = .{ .w = .fill, .h = .fill } } };
            }
            pub fn fixedSpacer(px: f32) Element {
                return .{ .kind = .{ .spacer = .{ .w = .{ .px = px }, .h = .{ .px = px } } } };
            }
            pub fn divider() Element {
                return .{ .kind = .divider };
            }
            pub fn custom(opts: CustomOpts) Element {
                return .{ .kind = .{ .custom = opts } };
            }
        };

        // --------------------------------------------------------------------
        // Ergonomic Element Constructors
        // --------------------------------------------------------------------

        /// Arena-backed tree builder: duplicates child slices into `uic.arena` so helper functions
        /// can safely return `V.Element` trees containing `&.{ ... }` literals with zero heap frees.
        pub const Builder = struct {
            arena: std.mem.Allocator,

            fn dupeChildren(self: Builder, children: []const Element) []const Element {
                if (children.len == 0) return &.{};
                return self.arena.dupe(Element, children) catch &.{};
            }

            pub fn col(self: Builder, opts: ContainerOpts, children: []const Element) Element {
                return .{ .kind = .{ .col = .{ .opts = opts, .children = self.dupeChildren(children) } } };
            }

            pub fn row(self: Builder, opts: ContainerOpts, children: []const Element) Element {
                return .{ .kind = .{ .row = .{ .opts = opts, .children = self.dupeChildren(children) } } };
            }

            pub fn scroll(self: Builder, opts: ScrollOpts, children: []const Element) Element {
                return .{ .kind = .{ .scroll = .{ .opts = opts, .children = self.dupeChildren(children) } } };
            }

            pub fn collapsible(self: Builder, opts: CollapsibleOpts, children: []const Element) Element {
                return .{ .kind = .{ .collapsible = .{ .opts = opts, .children = self.dupeChildren(children) } } };
            }

            pub fn list(self: Builder) ListBuilder {
                return .{ .arena = self.arena };
            }

            pub fn listCap(self: Builder, cap: usize) ListBuilder {
                var lb = ListBuilder{ .arena = self.arena };
                lb.items.ensureTotalCapacity(self.arena, cap) catch {};
                return lb;
            }

            /// Creates an inline deferred callback (`CommandQueue(Ctx).Callback`) backed by `uic.arena`
            /// when `Action` is a `CommandQueue(Ctx).Callback`.
            pub fn on(self: Builder, captures: anytype, comptime func: anytype) Action {
                comptime {
                    if (!@hasDecl(Action, "is_deferred_callback")) {
                        @compileError("Builder.on() requires View(CommandQueue(Ctx).Callback)");
                    }
                }
                return CommandQueue(Action.QueueContext).bind(self.arena, captures, func);
            }

            /// Creates an inline deferred callback (`CommandQueue(Ctx).Callback`) from a zero-capture or
            /// implicitly-capturing `0.17.0+zhigh` lambda (`b.call(ctx => ...)`), function, or callable struct.
            pub fn call(self: Builder, func: anytype) Action {
                comptime {
                    if (!@hasDecl(Action, "is_deferred_callback")) {
                        @compileError("Builder.call() requires View(CommandQueue(Ctx).Callback)");
                    }
                }
                return CommandQueue(Action.QueueContext).bindLambda(self.arena, func);
            }
        };

        pub fn builder(uic: *Context) Builder {
            return .{ .arena = uic.arena };
        }

        pub fn empty() Element {
            return .{ .kind = .empty };
        }

        pub fn col(opts: ContainerOpts, children: []const Element) Element {
            return .{ .kind = .{ .col = .{ .opts = opts, .children = children } } };
        }

        pub fn row(opts: ContainerOpts, children: []const Element) Element {
            return .{ .kind = .{ .row = .{ .opts = opts, .children = children } } };
        }

        pub fn scroll(opts: ScrollOpts, children: []const Element) Element {
            return .{ .kind = .{ .scroll = .{ .opts = opts, .children = children } } };
        }

        pub fn collapsible(opts: CollapsibleOpts, children: []const Element) Element {
            return .{ .kind = .{ .collapsible = .{ .opts = opts, .children = children } } };
        }

        pub fn text(value: []const u8, opts: TextOpts) Element {
            return .{ .kind = .{ .text = .{ .value = value, .opts = opts } } };
        }

        pub fn btn(label: []const u8, opts: BtnOpts) Element {
            return .{ .kind = .{ .btn = .{ .label = label, .opts = opts } } };
        }

        pub fn textField(id: []const u8, buf_ptr: anytype, opts: TextFieldOpts) Element {
            const PtrT = @TypeOf(buf_ptr);
            const BufT = @typeInfo(PtrT).pointer.child;
            const Trampoline = struct {
                fn run(uic: *Context, raw: *anyopaque, field_id: []const u8, placeholder: []const u8, h: f32) ui_root.TextFieldResult {
                    const b: *BufT = @ptrCast(@alignCast(raw));
                    return uic.textFieldInline(field_id, b, placeholder, .{ .w = .fill, .h = h });
                }
            };
            return .{ .kind = .{ .text_field = .{
                .id = id,
                .buf_ptr = @ptrCast(buf_ptr),
                .run = Trampoline.run,
                .opts = opts,
            } } };
        }

        pub fn textArea(id: []const u8, buf_ptr: anytype, opts: TextFieldOpts) Element {
            const PtrT = @TypeOf(buf_ptr);
            const BufT = @typeInfo(PtrT).pointer.child;
            const Trampoline = struct {
                fn run(uic: *Context, raw: *anyopaque, field_id: []const u8, placeholder: []const u8, h: f32) ui_root.TextFieldResult {
                    const b: *BufT = @ptrCast(@alignCast(raw));
                    return uic.textAreaInline(field_id, b, placeholder, .fill, h);
                }
            };
            var area_opts = opts;
            if (area_opts.h < 44.0) area_opts.h = 64.0;
            return .{ .kind = .{ .text_field = .{
                .id = id,
                .buf_ptr = @ptrCast(buf_ptr),
                .run = Trampoline.run,
                .opts = area_opts,
            } } };
        }

        pub fn sash(opts: SashOpts) Element {
            return .{ .kind = .{ .sash = opts } };
        }

        pub fn searchPill(opts: SearchPillOpts) Element {
            return .{ .kind = .{ .search_pill = opts } };
        }

        pub fn banner(msg: []const u8, severity: BannerSeverity) Element {
            if (msg.len == 0) return empty();
            return .{ .kind = .{ .banner = .{ .text = msg, .severity = severity } } };
        }

        pub fn spacer() Element {
            return .{ .kind = .{ .spacer = .{ .w = .fill, .h = .fill } } };
        }

        pub fn fixedSpacer(px: f32) Element {
            return .{ .kind = .{ .spacer = .{ .w = .{ .px = px }, .h = .{ .px = px } } } };
        }

        pub fn divider() Element {
            return .{ .kind = .divider };
        }

        pub fn custom(opts: CustomOpts) Element {
            return .{ .kind = .{ .custom = opts } };
        }

        /// Arena-backed dynamic child list builder (zero heap frees; resets with `uic.arena`).
        pub const ListBuilder = struct {
            arena: std.mem.Allocator,
            items: std.ArrayListUnmanaged(Element) = .empty,

            pub fn init(uic: *Context) ListBuilder {
                return .{ .arena = uic.arena };
            }

            pub fn initCapacity(uic: *Context, cap: usize) ListBuilder {
                var lb = ListBuilder{ .arena = uic.arena };
                lb.items.ensureTotalCapacity(uic.arena, cap) catch {};
                return lb;
            }

            pub fn add(self: *ListBuilder, elem: Element) void {
                if (elem.kind == .empty) return;
                self.items.append(self.arena, elem) catch {};
            }

            pub fn slice(self: *const ListBuilder) []const Element {
                return self.items.items;
            }
        };

        // --------------------------------------------------------------------
        // Measure Pass (O(N), zero heap allocation)
        // --------------------------------------------------------------------

        const MeasuredSize = struct { w: f32, h: f32 };

        fn measureBannerHeight(uic: *Context, msg: []const u8, avail_w: f32) f32 {
            if (msg.len == 0) return 0.0;
            const max_w = @max(40.0, avail_w - 20.0);
            const lines = uic.wrapText(uic.font_mono, msg, max_w);
            if (lines.len == 0) return 0.0;
            return @as(f32, @floatFromInt(lines.len)) * uic.ux.label_h +
                @as(f32, @floatFromInt(lines.len - 1)) * 2.0 + 8.0;
        }

        fn measureElement(uic: *Context, elem: Element, avail_w: f32, avail_h: f32) MeasuredSize {
            return switch (elem.kind) {
                .empty => .{ .w = 0, .h = 0 },
                .divider => .{ .w = avail_w, .h = 1.0 },
                .spacer => |sp| .{
                    .w = switch (sp.w) {
                        .px => |v| v,
                        .fit => 0,
                        .flex => 0,
                    },
                    .h = switch (sp.h) {
                        .px => |v| v,
                        .fit => 0,
                        .flex => 0,
                    },
                },
                .text => |t| blk: {
                    const role: graphics.FontRole = if (t.opts.mono) .mono else .body;
                    const base_sz = uic.font_sizes.sizeForRole(role);
                    const eff_sz = t.opts.font_size orelse base_sz;
                    const scale = if (base_sz > 0.0) eff_sz / base_sz else 1.0;
                    const raw_w = uic.measureTextRole(role, t.value) * scale + 8.0;
                    const clamped_w = if (t.opts.max_w) |mw| @min(raw_w, mw) else raw_w;
                    const w = switch (t.opts.w) {
                        .px => |v| v,
                        .fit => @min(avail_w, clamped_w),
                        .flex => avail_w,
                    };
                    const h = switch (t.opts.h) {
                        .px => |v| v,
                        .fit => uic.ux.label_h,
                        .flex => avail_h,
                    };
                    break :blk .{ .w = w, .h = h };
                },
                .btn => |b| blk: {
                    const resolved = uic.resolveIdAndLabel(b.label);
                    const role: graphics.FontRole = if (b.opts.compact) .mono else .body;
                    const pad: f32 = if (b.opts.compact) 10.0 else 20.0;
                    const min_w: f32 = if (b.opts.compact) b.opts.h else 44.0;
                    const w = switch (b.opts.w) {
                        .px => |v| v,
                        .fit => @max(min_w, uic.measureTextRole(role, resolved.display) + pad),
                        .flex => avail_w,
                    };
                    break :blk .{ .w = w, .h = b.opts.h };
                },
                .text_field => |tf| .{
                    .w = switch (tf.opts.w) {
                        .px => |v| v,
                        .fit, .flex => avail_w,
                    },
                    .h = tf.opts.h,
                },
                .sash => |s| .{
                    .w = if (s.vertical) 5.0 else avail_w,
                    .h = if (s.vertical) avail_h else 5.0,
                },
                .search_pill => |sp| .{
                    .w = switch (sp.w) {
                        .px => |v| v,
                        .fit, .flex => avail_w,
                    },
                    .h = sp.h,
                },
                .banner => |bn| .{ .w = avail_w, .h = measureBannerHeight(uic, bn.text, avail_w) },
                .custom => |cu| .{
                    .w = switch (cu.w) {
                        .px => |v| v,
                        .fit, .flex => avail_w,
                    },
                    .h = switch (cu.h) {
                        .px => |v| v,
                        .fit, .flex => avail_h,
                    },
                },
                .scroll => |s| .{
                    .w = switch (s.opts.w) {
                        .px => |v| v,
                        .fit, .flex => avail_w,
                    },
                    .h = switch (s.opts.h) {
                        .px => |v| v,
                        .fit, .flex => avail_h,
                    },
                },
                .collapsible => |c| blk: {
                    const is_open = uic.latch(bool, c.opts.expanded.*);
                    const hdr_h: f32 = 26.0;
                    if (!is_open) break :blk .{ .w = avail_w, .h = hdr_h };
                    const body_h: f32 = if (c.opts.scroll_id.len > 0)
                        c.opts.max_body_h
                    else inner: {
                        var sum: f32 = 0;
                        var live: usize = 0;
                        for (c.children) |ch| {
                            if (ch.kind == .empty) continue;
                            const m = measureElement(uic, ch, avail_w, avail_h);
                            sum += m.h;
                            live += 1;
                        }
                        if (live > 1) sum += @as(f32, @floatFromInt(live - 1)) * c.opts.gap;
                        break :inner @min(c.opts.max_body_h, sum + 6.0);
                    };
                    break :blk .{ .w = avail_w, .h = hdr_h + body_h };
                },
                .col => |c| blk: {
                    const pad_x = c.opts.padding.left + c.opts.padding.right;
                    const pad_y = c.opts.padding.top + c.opts.padding.bottom;
                    const w = switch (c.opts.w) {
                        .px => |v| v,
                        .fit, .flex => avail_w,
                    };
                    const inner_w = @max(0.0, w - pad_x);
                    const h = switch (c.opts.h) {
                        .px => |v| v,
                        .flex => avail_h,
                        .fit => inner: {
                            var sum: f32 = 0.0;
                            var live: usize = 0;
                            for (c.children) |ch| {
                                if (ch.kind == .empty) continue;
                                const m = measureElement(uic, ch, inner_w, avail_h);
                                sum += m.h;
                                live += 1;
                            }
                            if (live > 1) sum += @as(f32, @floatFromInt(live - 1)) * c.opts.gap;
                            break :inner sum + pad_y;
                        },
                    };
                    break :blk .{ .w = w, .h = h };
                },
                .row => |r| blk: {
                    const pad_x = r.opts.padding.left + r.opts.padding.right;
                    const pad_y = r.opts.padding.top + r.opts.padding.bottom;
                    const w = switch (r.opts.w) {
                        .px => |v| v,
                        .flex => avail_w,
                        .fit => inner: {
                            var sum: f32 = 0.0;
                            var live: usize = 0;
                            for (r.children) |ch| {
                                if (ch.kind == .empty) continue;
                                const m = measureElement(uic, ch, avail_w, avail_h);
                                sum += m.w;
                                live += 1;
                            }
                            if (live > 1) sum += @as(f32, @floatFromInt(live - 1)) * r.opts.gap;
                            break :inner @min(avail_w, sum + pad_x);
                        },
                    };
                    const h = switch (r.opts.h) {
                        .px => |v| v,
                        .flex => avail_h,
                        .fit => inner: {
                            var max_h: f32 = 0.0;
                            for (r.children) |ch| {
                                if (ch.kind == .empty) continue;
                                const m = measureElement(uic, ch, @max(0.0, w - pad_x), avail_h);
                                if (m.h > max_h) max_h = m.h;
                            }
                            break :inner max_h + pad_y;
                        },
                    };
                    break :blk .{ .w = w, .h = h };
                },
            };
        }

        // --------------------------------------------------------------------
        // Arrange & Render Pass (Two-Phase Safe, Native + Skia)
        // --------------------------------------------------------------------

        /// Renders `root` into the current `ui.Context` container (consuming `w` x `h`),
        /// dispatching triggered actions to `sink`.
        pub fn render(uic: *Context, root: Element, w: f32, h: f32, sink: ActionSink) void {
            const rect = uic.nextRect(w, h);
            renderAt(uic, root, rect, sink);
        }

        fn renderAt(uic: *Context, elem: Element, rect: RectData, sink: ActionSink) void {
            const rw = @max(0.0, rect.right - rect.left);
            const rh = @max(0.0, rect.bottom - rect.top);
            if (elem.kind == .empty or rw <= 0.0 or rh <= 0.0) return;

            switch (elem.kind) {
                .empty => {},
                .divider => {
                    uic.pushContainer(rect, .{
                        .direction = .column,
                        .padding = Padding.all(0),
                        .bg_color = uic.theme.border_subtle,
                    });
                    uic.endBox();
                },
                .spacer => {},
                .text => |t| {
                    const role: graphics.FontRole = if (t.opts.mono) .mono else .body;
                    const font = if (t.opts.mono) uic.font_mono else uic.font_body;
                    const base_sz = uic.font_sizes.sizeForRole(role);
                    const eff_sz = t.opts.font_size orelse base_sz;
                    const scale = if (base_sz > 0.0) eff_sz / base_sz else 1.0;
                    const max_txt_w = @max(8.0, rw - 6.0);
                    const needs_elide = (t.opts.elide != .none) and (uic.measureTextRole(role, t.value) * scale > max_txt_w);
                    const disp = if (!needs_elide)
                        t.value
                    else switch (t.opts.elide) {
                        .none => t.value,
                        .right => ui_root.elideTextToWidth(uic, font, t.value, max_txt_w / scale),
                        .left => ui_root.leftElideTextToWidth(uic, font, t.value, max_txt_w / scale),
                    };
                    if (t.opts.font_size != null and uic.useNativeForSurface(rect)) {
                        if (uic.pass == .input) {
                            const eff_col = t.opts.color orelse uic.theme.text_primary;
                            const wid = uic.structuralAutoWid(0x3040_1AB2);
                            const label_h = @min(rh, eff_sz + 6.0);
                            const lr = Rect.xywh(rect.left, rect.top + (rh - label_h) * 0.5, rw, label_h);
                            uic.emitNativeWidget((graphics.NativeWidgetDesc{
                                .wid = wid,
                                .kind = .label,
                                .font_role = role,
                                .font_size = eff_sz,
                                .flags = .{ .in_overlay = uic.in_overlay },
                                .bounds = lr,
                                .clip_rect = uic.activeClipRect(),
                                .fg_color = eff_col,
                                .z_order = if (uic.in_overlay) 1 else 0,
                            }).withText(disp));
                        }
                        return;
                    }
                    const top_pad = @max(0.0, (rh - uic.ux.label_h) * 0.5);
                    uic.pushContainer(rect, .{
                        .direction = .column,
                        .padding = .{ .left = 0, .top = top_pad, .right = 0, .bottom = 0 },
                        .gap = 0,
                        .bg_color = Color.transparent,
                    });
                    defer uic.endBox();
                    if (t.opts.mono) {
                        uic.monoLabel(disp, t.opts.color);
                    } else {
                        uic.label(disp, t.opts.color);
                    }
                },
                .btn => |b| {
                    uic.pushContainer(rect, .{
                        .direction = .row,
                        .padding = Padding.all(0),
                        .gap = 0,
                        .bg_color = Color.transparent,
                    });
                    defer uic.endBox();
                    const clicked = if (b.opts.compact)
                        renderCompactBtn(uic, b.label, rw, rh)
                    else
                        uic.btn(b.label, .{ .w = .pixels(rw), .h = rh, .variant = b.opts.variant });
                    if (clicked) {
                        if (b.opts.on_click) |act| sink.push(act);
                    }
                },
                .text_field => |tf| {
                    uic.pushContainer(rect, .{
                        .direction = .row,
                        .padding = Padding.all(0),
                        .gap = 0,
                        .bg_color = Color.transparent,
                    });
                    defer uic.endBox();
                    const res = tf.run(uic, tf.buf_ptr, tf.id, tf.opts.placeholder, rh);
                    if (res.submitted) {
                        if (tf.opts.on_submit) |act| sink.push(act);
                    }
                    if (res.changed) {
                        if (tf.opts.on_change) |act| sink.push(act);
                    }
                },
                .sash => |s| {
                    uic.pushContainer(rect, .{
                        .direction = if (s.vertical) .row else .column,
                        .padding = Padding.all(0),
                        .gap = 0,
                        .bg_color = Color.transparent,
                    });
                    defer uic.endBox();
                    const length = if (s.vertical) rh else rw;
                    const anchor = s.anchor orelse if (s.vertical)
                        (if (s.invert_drag) rect.right - 2.5 else rect.left + 2.5)
                    else
                        (if (s.invert_drag) rect.bottom - 2.5 else rect.top + 2.5);
                    _ = uic.resizableSash(s.id, s.vertical, length, s.value, s.min, s.max, anchor, s.invert_drag);
                },
                .search_pill => |sp| {
                    const clip = uic.activeClipRect();
                    if (uic.searchPill(sp.id, sp.text, sp.active, rect, clip)) {
                        if (sp.on_click) |act| sink.push(act);
                    }
                    if (sp.on_right_click) |act| {
                        if (uic.pass == .input and uic.right_mouse_pressed and Rect.contains(rect, uic.mouse_x, uic.mouse_y)) {
                            sink.push(act);
                        }
                    }
                },
                .banner => |bn| {
                    uic.pushContainer(rect, .{
                        .direction = .column,
                        .padding = Padding.all(0),
                        .gap = 0,
                        .bg_color = Color.transparent,
                    });
                    defer uic.endBox();
                    uic.wrappedBanner(bn.text, bn.severity);
                },
                .custom => |cu| {
                    cu.draw(uic, rect, cu.user_ctx, sink);
                },
                .scroll => |s| {
                    uic.pushContainer(rect, .{
                        .direction = .column,
                        .padding = Padding.all(0),
                        .gap = 0,
                        .bg_color = Color.transparent,
                    });
                    defer uic.endBox();
                    var sc = uic.scrollPanel(s.opts.id, .{
                        .w = .pixels(rw),
                        .h = .pixels(rh),
                        .padding = s.opts.padding,
                        .gap = s.opts.gap,
                        .bg_color = s.opts.bg_color,
                    });
                    defer sc.end();
                    const inner_w = @max(1.0, rw - s.opts.padding.left - s.opts.padding.right - 8.0);
                    for (s.children, 0..) |ch, ci| {
                        if (ch.kind == .empty) continue;
                        var id_guard = uic.scopedId(ci);
                        defer id_guard.end();
                        const m = measureElement(uic, ch, inner_w, rh);
                        const cr = uic.nextRect(inner_w, m.h);
                        renderAt(uic, ch, cr, sink);
                    }
                },
                .collapsible => |c| {
                    uic.pushContainer(rect, .{
                        .direction = .column,
                        .padding = Padding.all(0),
                        .gap = 0,
                        .bg_color = Color.transparent,
                    });
                    defer uic.endBox();
                    if (uic.collapsibleSection(c.opts.label, c.opts.expanded, c.opts.badge)) {
                        const body_h = @max(24.0, rh - 26.0);
                        if (c.opts.scroll_id.len > 0) {
                            var sc = uic.scrollPanel(c.opts.scroll_id, .{
                                .w = .pixels(rw),
                                .h = .pixels(body_h),
                                .padding = Padding.xy(4, 2),
                                .gap = c.opts.gap,
                                .bg_color = Color.transparent,
                            });
                            defer sc.end();
                            const inner_w = @max(1.0, rw - 16.0);
                            for (c.children, 0..) |ch, ci| {
                                if (ch.kind == .empty) continue;
                                var id_guard = uic.scopedId(ci);
                                defer id_guard.end();
                                const m = measureElement(uic, ch, inner_w, body_h);
                                const cr = uic.nextRect(inner_w, m.h);
                                renderAt(uic, ch, cr, sink);
                            }
                        } else {
                            for (c.children, 0..) |ch, ci| {
                                if (ch.kind == .empty) continue;
                                var id_guard = uic.scopedId(ci);
                                defer id_guard.end();
                                const m = measureElement(uic, ch, rw, body_h);
                                const cr = uic.nextRect(rw, m.h);
                                renderAt(uic, ch, cr, sink);
                            }
                        }
                    }
                },
                .col => |c| renderContainer(uic, rect, c.opts, c.children, true, sink),
                .row => |r| renderContainer(uic, rect, r.opts, r.children, false, sink),
            }
        }

        fn renderCompactBtn(uic: *Context, raw_label: []const u8, w: f32, h: f32) bool {
            const resolved = uic.resolveIdAndLabel(raw_label);
            const r = uic.nextRect(w, h);
            const native_surface = uic.useNativeForSurface(r);
            const clicked = uic.pollClickControl(resolved.wid, r, native_surface);
            const hovered = (uic.hot_id == resolved.wid);

            if (native_surface and uic.pass == .input) {
                const clip = uic.activeClipRect();
                const z: u32 = if (uic.in_overlay) 1 else 0;
                uic.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                    .font_role = .mono,
                    .font_size = 11.0,
                    .flags = .{ .borderless = true, .in_overlay = uic.in_overlay },
                    .bounds = r,
                    .clip_rect = clip,
                    .corner_radius = 3.5,
                    .bg_color = if (hovered) uic.theme.control_hover else Color.withAlpha(uic.theme.control_bg, 160),
                    .fg_color = if (hovered) uic.theme.text_primary else uic.theme.text_muted,
                    .z_order = z,
                }).withText(resolved.display));
            } else if (!native_surface and uic.shouldPaint(r)) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(if (hovered) uic.theme.control_hover else uic.theme.control_bg);
                uic.canvas.drawRoundRect(r, 3.5, 3.5, uic.paint);
                const tw = uic.measureTextCached(uic.font_mono, resolved.display);
                uic.paint.setColor(if (hovered) uic.theme.text_primary else uic.theme.text_muted);
                uic.drawTextCached(uic.font_mono, resolved.display, r.left + (w - tw) * 0.5, r.top + (h + 8.0) * 0.5);
            }
            return clicked;
        }

        fn renderContainer(
            uic: *Context,
            rect: RectData,
            opts: ContainerOpts,
            children: []const Element,
            is_col: bool,
            sink: ActionSink,
        ) void {
            const has_click = (opts.on_click != null or opts.on_right_click != null);
            const wid: u64 = if (opts.id.len > 0) uic.resolveIdAndLabel(opts.id).wid else 0;
            const hovered = if (has_click and wid != 0) uic.isHovered(rect) else false;
            const bg = if (hovered and opts.hover_bg != null) opts.hover_bg.? else opts.bg_color;

            // Compute child rects first so clickable rows can exclude interactive child button rects.
            const inner_left = rect.left + opts.padding.left;
            const inner_top = rect.top + opts.padding.top;
            const inner_w = @max(0.0, (rect.right - rect.left) - opts.padding.left - opts.padding.right);
            const inner_h = @max(0.0, (rect.bottom - rect.top) - opts.padding.top - opts.padding.bottom);

            var fixed_sum: f32 = 0.0;
            var flex_total: f32 = 0.0;
            var live_count: usize = 0;

            const sizes = uic.arena.alloc(f32, children.len) catch return;
            for (children, 0..) |ch, i| {
                if (ch.kind == .empty) {
                    sizes[i] = 0.0;
                    continue;
                }
                live_count += 1;
                const spec = if (is_col) ch.heightSpec() else ch.widthSpec();
                switch (spec) {
                    .flex => |wt| {
                        flex_total += @max(0.0, wt);
                        sizes[i] = 0.0;
                    },
                    .px => |v| {
                        sizes[i] = v;
                        fixed_sum += v;
                    },
                    .fit => {
                        const m = measureElement(uic, ch, inner_w, inner_h);
                        const v = if (is_col) m.h else m.w;
                        sizes[i] = v;
                        fixed_sum += v;
                    },
                }
            }

            const total_gap: f32 = if (live_count > 1) @as(f32, @floatFromInt(live_count - 1)) * opts.gap else 0.0;
            const axis_avail = if (is_col) inner_h else inner_w;
            const flex_space = @max(0.0, axis_avail - fixed_sum - total_gap);

            if (flex_total > 0.0) {
                for (children, 0..) |ch, i| {
                    if (ch.kind == .empty) continue;
                    const spec = if (is_col) ch.heightSpec() else ch.widthSpec();
                    if (spec == .flex) {
                        sizes[i] = flex_space * (@max(0.0, spec.flex) / flex_total);
                    }
                }
            }

            // Determine row hit rect (exclude trailing interactive child buttons on rows).
            var hit_right = rect.right;
            if (!is_col and has_click) {
                var cx = inner_left;
                for (children, 0..) |ch, i| {
                    if (ch.kind == .empty) continue;
                    if (ch.kind == .btn) {
                        if (cx < hit_right) hit_right = cx;
                    }
                    cx += sizes[i] + opts.gap;
                }
            }

            if (has_click and wid != 0) {
                const hit_r = Rect.ltrb(rect.left, rect.top, @max(rect.left + 8.0, hit_right), rect.bottom);
                const native_surface = uic.useNativeForSurface(rect);
                if (uic.pollClickControl(wid, hit_r, native_surface)) {
                    if (opts.on_click) |act| sink.push(act);
                } else if (uic.pass == .input and uic.right_mouse_pressed and uic.isHovered(hit_r)) {
                    if (opts.on_right_click) |act| sink.push(act);
                }
                if (native_surface and uic.pass == .input) {
                    const clip = uic.activeClipRect();
                    const z: u32 = if (uic.in_overlay) 1 else 0;
                    uic.emitNativeWidget((graphics.NativeWidgetDesc{
                        .wid = wid,
                        .kind = .button,
                        .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                        .flags = .{ .borderless = true, .in_overlay = uic.in_overlay },
                        .bounds = hit_r,
                        .clip_rect = clip,
                        .corner_radius = opts.corner_radius,
                        .bg_color = bg,
                        .fg_color = Color.transparent,
                        .z_order = z,
                    }).withText(""));
                }
            }

            // Keep this container pushed on `uic.stack` while rendering children so
            // `structuralAutoWid` sees the full container depth + per-child `item_count`
            // without polluting `uic.id_stack` for explicit `##id` widgets.
            const drew_native_bg = has_click and wid != 0 and uic.useNativeForSurface(rect);
            const eff_bg = if (drew_native_bg) Color.transparent else bg;
            const eff_bw = if (drew_native_bg) 0.0 else opts.border_width;
            uic.pushContainer(rect, .{
                .direction = if (is_col) .column else .row,
                .padding = Padding.all(0),
                .gap = 0,
                .bg_color = eff_bg,
                .border_color = opts.border_color,
                .border_width = eff_bw,
                .border_edges = opts.border_edges,
                .corner_radius = opts.corner_radius,
            });
            defer uic.endBox();

            // Arrange and render children in disjoint rects.
            var cursor = if (is_col) inner_top else inner_left;
            for (children, 0..) |ch, i| {
                if (ch.kind == .empty) continue;
                if (uic.stack_len > 0) {
                    uic.stack[uic.stack_len - 1].item_count += 1;
                }
                const sz = sizes[i];
                const child_rect = if (is_col)
                    Rect.xywh(inner_left, cursor, inner_w, sz)
                else blk: {
                    const cross_spec = ch.heightSpec();
                    const ch_h = switch (cross_spec) {
                        .px => |v| @min(inner_h, v),
                        .flex => inner_h,
                        .fit => @min(inner_h, measureElement(uic, ch, sz, inner_h).h),
                    };
                    const cy = inner_top + @max(0.0, (inner_h - ch_h) * 0.5);
                    break :blk Rect.xywh(cursor, cy, sz, ch_h);
                };
                const needs_scope = switch (ch.kind) {
                    .col, .row, .custom => false,
                    else => true,
                };
                if (needs_scope) {
                    var id_guard = uic.scopedId(i);
                    defer id_guard.end();
                    renderAt(uic, ch, child_rect, sink);
                } else {
                    renderAt(uic, ch, child_rect, sink);
                }
                cursor += sz + opts.gap;
            }
        }
    };
}

test "View(Action): two-phase flex layout distributes space without overlap and dispatches actions" {
    const TestAction = union(enum) {
        select_row: usize,
        revert: usize,
        stage: usize,
    };
    const V = View(TestAction);
    const Queue = struct {
        last: ?TestAction = null,
        count: usize = 0,
        pub fn push(self: *@This(), act: TestAction) void {
            self.last = act;
            self.count += 1;
        }
    };

    const platform = @import("platform");
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 260, .height = 300, .backend_mode = .native };
    pctx.bindHostStores(&store, &snap);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = Context.initNative(arena.allocator(), &pctx, .{});
    defer uic.deinit();

    var q = Queue{};
    const sink = V.ActionSink.fromQueue(Queue, &q);
    var expanded = true;

    const buildTree = struct {
        fn make(uic_ptr: *Context, exp: *bool) V.Element {
            const b = V.builder(uic_ptr);
            var rows = b.list();
            rows.add(b.row(.{
                .id = "##vcs_row_0",
                .h = .pixels(22),
                .padding = Padding.xy(6, 0),
                .gap = 4,
                .on_click = .{ .select_row = 0 },
            }, &.{
                V.text("A", .{ .mono = true, .w = .pixels(16) }),
                V.text("very_long_filename_that_should_elide.zig", .{ .w = .fill, .elide = .right }),
                V.text("src/features", .{ .mono = true, .max_w = 72, .elide = .left }),
                V.btn("↺##rev_0", .{ .compact = true, .h = 17, .on_click = .{ .revert = 0 } }),
                V.btn("+##stg_0", .{ .compact = true, .h = 17, .on_click = .{ .stage = 0 } }),
            }));

            return b.col(.{ .w = .fill, .h = .fill, .gap = 2 }, &.{
                V.text("SOURCE CONTROL", .{ .h = .pixels(28) }),
                V.banner("error: nothing to commit in working tree", .err),
                b.scroll(.{ .id = "##test_changes", .h = .fill }, rows.slice()),
                b.collapsible(.{
                    .label = "COMMITS (1)",
                    .expanded = exp,
                    .max_body_h = 80,
                }, &.{
                    V.text("Initial commit", .{ .w = .fill }),
                }),
            });
        }
    };

    // Pass 1: input
    uic.beginPass(.input, arena.allocator(), undefined, Rect.xywh(0, 0, 260, 300), 0, 0, false, false, false);
    var root_box = uic.column(.{ .w = .pixels(260), .h = .pixels(300) });
    V.render(&uic, buildTree.make(&uic, &expanded), 260, 300, sink);
    root_box.end();
    uic.endPass();

    // Pass 2: paint (must succeed identically)
    uic.beginPass(.paint, arena.allocator(), undefined, Rect.xywh(0, 0, 260, 300), 0, 0, false, false, false);
    var root_box2 = uic.column(.{ .w = .pixels(260), .h = .pixels(300) });
    V.render(&uic, buildTree.make(&uic, &expanded), 260, 300, sink);
    root_box2.end();
    uic.endPass();

    // Verify native widgets emitted for the row do not overlap (filename ends before revert button, revert ends before stage)
    const descs = uic.native_staging_list.items;
    var rev_left: ?f32 = null;
    var stg_left: ?f32 = null;
    for (descs) |d| {
        const txt = d.textSlice();
        if (std.mem.eql(u8, txt, "↺")) rev_left = d.bounds.left;
        if (std.mem.eql(u8, txt, "+")) stg_left = d.bounds.left;
    }
    try std.testing.expect(rev_left != null);
    try std.testing.expect(stg_left != null);
    try std.testing.expect(rev_left.? + 17.0 <= stg_left.?);
    try std.testing.expect(stg_left.? + 17.0 <= 260.0);
}

test "CommandQueue: aligned value-captured callbacks drain cleanly between frames" {
    const Ctx = struct { sum: u64 = 0, last_flag: bool = false };
    const Q = CommandQueue(*Ctx);
    var q = Q{};
    defer q.deinit(std.testing.allocator);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cb1 = Q.bind(arena.allocator(), .{ @as(u64, 40), true }, struct {
        pub fn _(n: u64, flag: bool, ctx: *Ctx) void {
            ctx.sum += n;
            ctx.last_flag = flag;
        }
    });
    const cb2 = Q.bind(arena.allocator(), @as(u64, 2), struct {
        pub fn _(n: u64, ctx: *Ctx) void {
            ctx.sum += n;
        }
    });
    q.push(std.testing.allocator, cb1);
    q.push(std.testing.allocator, cb2);
    try std.testing.expect(q.hasPending());

    // Resetting the frame arena BEFORE drain proves payloads were copied safely into the queue!
    _ = arena.reset(.free_all);

    var ctx = Ctx{};
    q.drain(&ctx);
    try std.testing.expect(!q.hasPending());
    try std.testing.expectEqual(@as(u64, 42), ctx.sum);
    try std.testing.expect(ctx.last_flag);

    // Comptime safety checks: raw pointers rejected, POD & []const u8 accepted.
    try std.testing.expect(!isSafeCapture(*u32));
    try std.testing.expect(!isSafeCapture(struct { p: *const u8 }));
    try std.testing.expect(isSafeCapture([]const u8));
    try std.testing.expect(isSafeCapture(struct { []const u8, bool }));

    // Deep-copy test: stack buffer overwritten BEFORE drain still yields original string!
    const StrCtx = struct {
        buf: [64]u8 = @splat(0),
        len: usize = 0,
        flag: bool = false,
    };
    const SQ = CommandQueue(*StrCtx);
    var sq = SQ{};
    defer sq.deinit(std.testing.allocator);

    var stack_str: [16]u8 = undefined;
    @memcpy(stack_str[0..11], "src/main.zig"[0..11]);
    const cb_s = SQ.bind(arena.allocator(), .{ @as([]const u8, stack_str[0..11]), true }, struct {
        pub fn _(s: []const u8, fl: bool, sc: *StrCtx) void {
            @memcpy(sc.buf[0..s.len], s);
            sc.len = s.len;
            sc.flag = fl;
        }
    });
    sq.push(std.testing.allocator, cb_s);
    // Clobber BOTH the original stack buffer AND the frame arena before drain!
    @memset(&stack_str, 'X');
    _ = arena.reset(.free_all);

    var sctx = StrCtx{};
    sq.drain(&sctx);
    try std.testing.expectEqualStrings("src/main.zi", sctx.buf[0..sctx.len]);
    try std.testing.expect(sctx.flag);

    // Capturing lambda struct (identical layout to 0.17.0+zhigh `ctx => ...` closures):
    // `__env` holds value-captured `[]const u8` + `bool`; stack buffer + arena are wiped before drain.
    const FakeClosure = struct {
        __env: struct { __c0: []const u8, __c1: bool },
        pub fn call(self: *const @This(), sc: *StrCtx) void {
            const s = self.__env.__c0;
            @memcpy(sc.buf[0..s.len], s);
            sc.len = s.len;
            sc.flag = self.__env.__c1;
        }
    };
    const UnsafeClosure = struct {
        __env: struct { __c0: *const u8 },
        pub fn call(_: *const @This(), _: *StrCtx) void {}
    };
    try std.testing.expect(isSafeCapture(FakeClosure));
    try std.testing.expect(!isSafeCapture(UnsafeClosure));

    var stack_str2: [16]u8 = undefined;
    @memcpy(stack_str2[0..10], "hello_zig!"[0..10]);
    const cb_lam = SQ.bindLambda(arena.allocator(), FakeClosure{
        .__env = .{ .__c0 = stack_str2[0..10], .__c1 = true },
    });
    sq.push(std.testing.allocator, cb_lam);
    @memset(&stack_str2, 'Z');
    _ = arena.reset(.free_all);

    var sctx2 = StrCtx{};
    sq.drain(&sctx2);
    try std.testing.expectEqualStrings("hello_zig!", sctx2.buf[0..sctx2.len]);
    try std.testing.expect(sctx2.flag);
}

test "CommandQueue: capture safety matrix, edge cases, and steady-state zero-alloc memory budget" {
    // 1. Exhaustive compile-time capture safety matrix.
    const SafeEnum = enum(u8) { a, b };
    const SafePod = struct { id: u32, kind: SafeEnum, coords: [2]f32 };
    const SafeNested = struct {
        __env: struct {
            __c0: []const u8,
            __c1: ?[]const u8,
            __c2: [:0]const u8,
            __c3: *const [4:0]u8,
            __c4: SafePod,
        },
        pub fn call(_: *const @This(), _: *usize) void {}
    };
    const UnsafeMutSlice = struct {
        __env: struct { __c0: []u8 },
        pub fn call(_: *const @This(), _: *usize) void {}
    };
    const UnsafeU32Slice = struct {
        __env: struct { __c0: []const u32 },
        pub fn call(_: *const @This(), _: *usize) void {}
    };
    const UnsafeOptPtr = struct {
        __env: struct { __c0: ?*const u8 },
        pub fn call(_: *const @This(), _: *usize) void {}
    };
    const UnsafeManyPtr = struct {
        __env: struct { __c0: [*]const u8 },
        pub fn call(_: *const @This(), _: *usize) void {}
    };
    try std.testing.expect(isSafeCapture(SafePod));
    try std.testing.expect(isSafeCapture(?[]const u8));
    try std.testing.expect(isSafeCapture([:0]const u8));
    try std.testing.expect(isSafeCapture(*const [4:0]u8));
    try std.testing.expect(isSafeCapture(SafeNested));
    try std.testing.expect(!isSafeCapture([]u8));
    try std.testing.expect(!isSafeCapture([]const u32));
    try std.testing.expect(!isSafeCapture(*u8));
    try std.testing.expect(!isSafeCapture(*const u8));
    try std.testing.expect(!isSafeCapture([*]const u8));
    try std.testing.expect(!isSafeCapture(UnsafeMutSlice));
    try std.testing.expect(!isSafeCapture(UnsafeU32Slice));
    try std.testing.expect(!isSafeCapture(UnsafeOptPtr));
    try std.testing.expect(!isSafeCapture(UnsafeManyPtr));

    // 2. Zero-capture lambdas consume 0 arena bytes and 0 queue bytes.
    const Stateless = struct {
        pub fn call(_: *const @This(), counter: *usize) void {
            counter.* += 1;
        }
    };
    var fba_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const Q = CommandQueue(*usize);
    const zero_cb = Q.bindLambda(fba.allocator(), Stateless{});
    try std.testing.expectEqual(@as(usize, 0), zero_cb.payload.len);
    try std.testing.expectEqual(@as(usize, 0), fba.end_index);

    // 3. Exact payload byte budget for capturing closure (header + string bytes, no bloat).
    const CaptureOne = struct {
        __env: struct { __c0: []const u8, __c1: u32, __c2: ?[]const u8 },
        pub fn call(self: *const @This(), total: *usize) void {
            total.* += self.__env.__c0.len + self.__env.__c1 + (if (self.__env.__c2) |o| o.len else 0);
        }
    };
    const path_str: []const u8 = "src/views/explorer.zig";
    const opt_str: ?[]const u8 = "diff";
    const cap_cb = Q.bindLambda(fba.allocator(), CaptureOne{
        .__env = .{ .__c0 = path_str, .__c1 = 7, .__c2 = opt_str },
    });
    const expected_bytes = @sizeOf(PackedType(CaptureOne)) + path_str.len + opt_str.?.len;
    try std.testing.expectEqual(expected_bytes, cap_cb.payload.len);
    try std.testing.expectEqual(expected_bytes, fba.end_index);

    // 4. Edge cases: empty string, null optional, sentinel-terminated slice & string literal.
    const EdgeCtx = struct {
        empty_ok: bool = false,
        null_ok: bool = false,
        sent_ok: bool = false,
        lit_ok: bool = false,
    };
    const EdgeClosure = struct {
        __env: struct {
            __c0: []const u8,
            __c1: ?[]const u8,
            __c2: [:0]const u8,
            __c3: *const [4:0]u8,
        },
        pub fn call(self: *const @This(), c: *EdgeCtx) void {
            c.empty_ok = self.__env.__c0.len == 0;
            c.null_ok = self.__env.__c1 == null;
            c.sent_ok = std.mem.eql(u8, self.__env.__c2, "abc") and self.__env.__c2.ptr[3] == 0;
            c.lit_ok = std.mem.eql(u8, self.__env.__c3, "test") and self.__env.__c3[4] == 0;
        }
    };
    const EQ = CommandQueue(*EdgeCtx);
    var eq = EQ{};
    defer eq.deinit(std.testing.allocator);
    var sent_buf: [4:0]u8 = .{ 'a', 'b', 'c', 0 };
    var lit_buf: [4:0]u8 = .{ 't', 'e', 's', 't' };
    const edge_cb = EQ.bindLambda(fba.allocator(), EdgeClosure{
        .__env = .{
            .__c0 = "",
            .__c1 = null,
            .__c2 = sent_buf[0..3 :0],
            .__c3 = &lit_buf,
        },
    });
    eq.push(std.testing.allocator, edge_cb);
    @memset(sent_buf[0..4], 'X');
    @memset(lit_buf[0..4], 'Y');
    fba.reset();
    var ectx = EdgeCtx{};
    eq.drain(&ectx);
    try std.testing.expect(ectx.empty_ok);
    try std.testing.expect(ectx.null_ok);
    try std.testing.expect(ectx.sent_ok);
    try std.testing.expect(ectx.lit_ok);

    // 5. Steady-state zero-allocation verification across 50 simulated frames.
    //    After 1 warmup frame, both `frame_arena` (via retain_capacity) and `CommandQueue`
    //    (via clearRetainingCapacity) must perform ZERO backing heap allocations.
    var q = Q{};
    defer q.deinit(std.testing.allocator);
    var frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame_arena.deinit();

    const rows_per_frame: usize = 64;
    // Warmup frame: allocates initial arena & queue capacities.
    {
        var tmp: [32]u8 = undefined;
        for (0..rows_per_frame) |i| {
            const s = std.fmt.bufPrint(&tmp, "file_{d:0>3}.zig", .{i}) catch unreachable;
            const cb = Q.bindLambda(frame_arena.allocator(), CaptureOne{
                .__env = .{ .__c0 = s, .__c1 = @intCast(i), .__c2 = if (i % 2 == 0) "s" else null },
            });
            q.push(std.testing.allocator, cb);
        }
        _ = frame_arena.reset(.retain_capacity);
        var sum: usize = 0;
        q.drain(&sum);
        try std.testing.expect(sum > 0);
        try std.testing.expectEqual(@as(usize, 0), q.entries.items.len);
        try std.testing.expectEqual(@as(usize, 0), q.bytes.items.len);
    }

    // Lock backing allocators to `failing_allocator`: any heap allocation will fail!
    const saved_child = frame_arena.child_allocator;
    frame_arena.child_allocator = std.testing.failing_allocator;
    defer frame_arena.child_allocator = saved_child;

    const steady_queue_cap = q.bytes.capacity;
    for (0..50) |_| {
        var tmp: [32]u8 = undefined;
        var expected_sum: usize = 0;
        for (0..rows_per_frame) |i| {
            const s = std.fmt.bufPrint(&tmp, "file_{d:0>3}.zig", .{i}) catch unreachable;
            const opt: ?[]const u8 = if (i % 2 == 0) "s" else null;
            expected_sum += s.len + i + (if (opt) |o| o.len else 0);
            const cb = Q.bindLambda(frame_arena.allocator(), CaptureOne{
                .__env = .{ .__c0 = s, .__c1 = @intCast(i), .__c2 = opt },
            });
            // Passing `failing_allocator` proves `CommandQueue.push` does 0 allocations in steady state.
            q.push(std.testing.failing_allocator, cb);
        }
        @memset(&tmp, '!');
        _ = frame_arena.reset(.retain_capacity);

        var actual_sum: usize = 0;
        q.drain(&actual_sum);
        try std.testing.expectEqual(expected_sum, actual_sum);
        try std.testing.expectEqual(@as(usize, 0), q.entries.items.len);
        try std.testing.expectEqual(@as(usize, 0), q.bytes.items.len);
    }
    try std.testing.expectEqual(steady_queue_cap, q.bytes.capacity);
}
