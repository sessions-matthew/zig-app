//! Pure-Zig WebAssembly 1.0 + Bulk-Memory Persistent VM (`src/platform/wasm_vm.zig`).
//!
//! Optimized JIT-free interpreter for iOS/iPadOS, Android & desktop:
//!   - Pre-decoded 16-byte flat IR (`DecodedOp`) with full 32-bit branch/else offsets — zero LEB128 parsing in hot loop
//!   - Load-time stack/index validator (`validateFunctionOps`) — elides per-op stack checks
//!   - Tail-call threaded dispatch (`@call(.always_tail, ...)`)
//!   - Heap-backed `eval_stack` and `ctrl_stack` with configurable `WasmLimits` — zero per-call C-stack bloat
//!   - Loop-and-call-only `steps_left` fuel checks & multi-return/bulk-memory support

const std = @import("std");

pub const WasmError = error{
    InvalidWasmMagic,
    UnexpectedEof,
    UnsupportedFeature,
    InvalidType,
    MissingExport,
    TrapUnreachable,
    OutOfMemoryBounds,
    StackUnderflow,
    StackOverflow,
    DivideByZero,
    StepLimitExceeded,
    UnknownImport,
    OutOfMemory,
};

pub const ValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
};

pub const Value = union(enum) {
    i32: i32,
    i64: i64,
    f32: f32,
    f64: f64,

    pub fn zeroFor(vt: u8) Value {
        return switch (vt) {
            0x7E => .{ .i64 = 0 },
            0x7D => .{ .f32 = 0.0 },
            0x7C => .{ .f64 = 0.0 },
            else => .{ .i32 = 0 },
        };
    }

    pub inline fn encode(self: Value) u64 {
        return switch (self) {
            .i32 => |v| @as(u32, @bitCast(v)),
            .i64 => |v| @bitCast(v),
            .f32 => |v| @as(u32, @bitCast(v)),
            .f64 => |v| @bitCast(v),
        };
    }

    pub inline fn decode(vt: u8, raw: u64) Value {
        return switch (vt) {
            0x7E => .{ .i64 = @bitCast(raw) },
            0x7D => .{ .f32 = @bitCast(@as(u32, @truncate(raw))) },
            0x7C => .{ .f64 = @bitCast(raw) },
            else => .{ .i32 = @bitCast(@as(u32, @truncate(raw))) },
        };
    }

    pub fn asI32(self: Value) WasmError!i32 {
        return switch (self) {
            .i32 => |v| v,
            else => error.InvalidType,
        };
    }

    pub fn asI64(self: Value) WasmError!i64 {
        return switch (self) {
            .i64 => |v| v,
            else => error.InvalidType,
        };
    }

    pub fn asF32(self: Value) WasmError!f32 {
        return switch (self) {
            .f32 => |v| v,
            else => error.InvalidType,
        };
    }

    pub fn asF64(self: Value) WasmError!f64 {
        return switch (self) {
            .f64 => |v| v,
            else => error.InvalidType,
        };
    }
};

pub const FuncSig = struct {
    param_len: u8 = 0,
    params: [32]u8 = @splat(0x7F),
    result_len: u8 = 0,
    results: [8]u8 = @splat(0x7F),
};

pub const WasmImportFunc = struct {
    module: []const u8,
    name: []const u8,
    type_idx: u32,
};

pub const WasmExport = struct {
    name: []const u8,
    kind: u8,
    idx: u32,
};

pub const WasmLimits = struct {
    max_eval_stack: usize = 32768,
    max_ctrl_stack: usize = 4096,
    max_call_depth: u32 = 256,
    steps_per_call: usize = 20_000_000,
    mem_max_pages: u32 = 512,
};

/// Fixed 16-byte pre-decoded instruction for zero-LEB128 hot-loop dispatch.
/// Uses full 32-bit `aux` for large `else_pc` / `br_table` counts / `data_idx`,
/// while packing `(block_type: i32, end_pc: u32)` cleanly inside `imm` for control ops.
const DecodedOp = struct {
    op: u8,
    sub: u8 = 0,
    short_imm: u16 = 0,
    aux: u32 = 0,
    imm: u64 = 0,

    inline fn imm32(self: DecodedOp) u32 {
        return @truncate(self.imm);
    }

    inline fn blockType(self: DecodedOp) i64 {
        const hi: u32 = @truncate(self.imm >> 32);
        return @as(i32, @bitCast(hi));
    }
};

comptime {
    std.debug.assert(@sizeOf(DecodedOp) == 16);
}

const WasmDefFunc = struct {
    type_idx: u32,
    local_count: u16,
    max_stack: u16 = 512,
    ops: []const DecodedOp,
    br_targets: []const u32,
};

const CtrlKind = enum(u8) { block, loop, if_block };

const CtrlFrame = struct {
    kind: CtrlKind,
    start_pc: u32,
    else_pc: u32,
    end_pc: u32,
    stack_height: usize,
    arity: usize,
    param_arity: usize,
};

pub const HostImportFn = *const fn (
    host_ctx: ?*anyopaque,
    rt: *WasmInstance,
    module: []const u8,
    name: []const u8,
    args: []const Value,
) WasmError!?Value;

pub const WasmInstance = struct {
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    types: []const FuncSig,
    imports: []const WasmImportFunc,
    funcs: []const WasmDefFunc,
    exports: []const WasmExport,
    globals: []u64,
    table: []?u32,
    data_segments: []const []const u8,
    mem: std.ArrayListUnmanaged(u8) = .empty,
    limits: WasmLimits = .{},
    mem_max_pages: u32 = 512,
    steps_per_call: usize = 20_000_000,
    steps_left: usize = 20_000_000,
    call_depth: u32 = 0,
    exited: bool = false,
    exit_code: u32 = 0,
    host_ctx: ?*anyopaque = null,
    import_fn: ?HostImportFn = null,
    eval_stack: []u64,
    ctrl_stack: []CtrlFrame,

    pub fn init(
        allocator: std.mem.Allocator,
        raw_wasm_bytes: []const u8,
        host_ctx: ?*anyopaque,
        import_fn: ?HostImportFn,
    ) WasmError!WasmInstance {
        return initWithLimits(allocator, raw_wasm_bytes, host_ctx, import_fn, .{});
    }

    pub fn initWithLimits(
        allocator: std.mem.Allocator,
        raw_wasm_bytes: []const u8,
        host_ctx: ?*anyopaque,
        import_fn: ?HostImportFn,
        limits: WasmLimits,
    ) WasmError!WasmInstance {
        const wasm_bytes = try allocator.dupe(u8, raw_wasm_bytes);
        errdefer allocator.free(wasm_bytes);

        var r = Reader{ .data = wasm_bytes };
        const hdr = try r.readBytes(8);
        if (!std.mem.eql(u8, hdr[0..4], "\x00asm")) return error.InvalidWasmMagic;

        var types_list = std.ArrayListUnmanaged(FuncSig).empty;
        errdefer types_list.deinit(allocator);
        var imports_list = std.ArrayListUnmanaged(WasmImportFunc).empty;
        errdefer imports_list.deinit(allocator);
        var func_type_indices = std.ArrayListUnmanaged(u32).empty;
        defer func_type_indices.deinit(allocator);
        var exports_list = std.ArrayListUnmanaged(WasmExport).empty;
        errdefer exports_list.deinit(allocator);
        var globals_list = std.ArrayListUnmanaged(u64).empty;
        errdefer globals_list.deinit(allocator);
        var table_list = std.ArrayListUnmanaged(?u32).empty;
        errdefer table_list.deinit(allocator);
        var funcs_list = std.ArrayListUnmanaged(WasmDefFunc).empty;
        errdefer {
            for (funcs_list.items) |fn_item| {
                allocator.free(fn_item.ops);
                allocator.free(fn_item.br_targets);
            }
            funcs_list.deinit(allocator);
        }

        var init_pages: u32 = 1;
        var max_pages: u32 = limits.mem_max_pages;
        var start_sec_func: ?u32 = null;
        var elem_bytes: ?[]const u8 = null;
        var data_bytes: ?[]const u8 = null;

        while (r.pos < wasm_bytes.len) {
            const sec_id = try r.readByte();
            const sec_len = try r.readUleb();
            const sec_payload = try r.readBytes(sec_len);
            var sr = Reader{ .data = sec_payload };
            switch (sec_id) {
                1 => {
                    const cnt = try sr.readUleb();
                    for (0..cnt) |_| {
                        const form = try sr.readByte();
                        if (form != 0x60) return error.UnsupportedFeature;
                        var sig = FuncSig{};
                        const pc = try sr.readUleb();
                        if (pc > sig.params.len) return error.UnsupportedFeature;
                        sig.param_len = @intCast(pc);
                        for (0..pc) |pi| {
                            sig.params[pi] = try sr.readByte();
                        }
                        const rc = try sr.readUleb();
                        if (rc > sig.results.len) return error.UnsupportedFeature;
                        sig.result_len = @intCast(rc);
                        for (0..rc) |ri| {
                            sig.results[ri] = try sr.readByte();
                        }
                        try types_list.append(allocator, sig);
                    }
                },
                2 => {
                    const cnt = try sr.readUleb();
                    for (0..cnt) |_| {
                        const mod_name = try sr.readName();
                        const fld_name = try sr.readName();
                        const kind = try sr.readByte();
                        switch (kind) {
                            0 => {
                                const tidx = try sr.readUleb();
                                try imports_list.append(allocator, .{ .module = mod_name, .name = fld_name, .type_idx = tidx });
                            },
                            1 => {
                                _ = try sr.readByte();
                                const lim = try sr.readLimits();
                                try table_list.appendNTimes(allocator, null, @min(lim.min, 32768));
                            },
                            2 => {
                                const lim = try sr.readLimits();
                                init_pages = @max(init_pages, lim.min);
                                if (lim.max) |mx| max_pages = @min(max_pages, mx);
                            },
                            3 => {
                                _ = try sr.readByte();
                                _ = try sr.readByte();
                                try globals_list.append(allocator, 0);
                            },
                            else => return error.UnsupportedFeature,
                        }
                    }
                },
                3 => {
                    const cnt = try sr.readUleb();
                    for (0..cnt) |_| {
                        try func_type_indices.append(allocator, try sr.readUleb());
                    }
                },
                4 => {
                    const cnt = try sr.readUleb();
                    if (cnt > 0) {
                        _ = try sr.readByte();
                        const lim = try sr.readLimits();
                        const need = @min(lim.min, 32768);
                        if (table_list.items.len < need) {
                            try table_list.appendNTimes(allocator, null, need - table_list.items.len);
                        }
                    }
                },
                5 => {
                    const cnt = try sr.readUleb();
                    if (cnt > 0) {
                        const lim = try sr.readLimits();
                        init_pages = @max(init_pages, lim.min);
                        if (lim.max) |mx| max_pages = @min(max_pages, mx);
                    }
                },
                6 => {
                    const cnt = try sr.readUleb();
                    for (0..cnt) |_| {
                        _ = try sr.readByte();
                        _ = try sr.readByte();
                        const init_v = try readInitExpr(&sr, globals_list.items);
                        try globals_list.append(allocator, init_v.encode());
                    }
                },
                7 => {
                    const cnt = try sr.readUleb();
                    for (0..cnt) |_| {
                        const name = try sr.readName();
                        const kind = try sr.readByte();
                        const idx = try sr.readUleb();
                        try exports_list.append(allocator, .{ .name = name, .kind = kind, .idx = idx });
                    }
                },
                8 => start_sec_func = try sr.readUleb(),
                9 => elem_bytes = sec_payload,
                10 => {
                    const cnt = try sr.readUleb();
                    for (0..cnt) |fi| {
                        const body_len = try r.readUlebOrFrom(&sr);
                        const body_slice = try sr.readBytes(body_len);
                        var br = Reader{ .data = body_slice };
                        const decl_groups = try br.readUleb();
                        var local_count: u32 = 0;
                        for (0..decl_groups) |_| {
                            const lcnt = try br.readUleb();
                            _ = try br.readByte();
                            local_count += @min(lcnt, 16384);
                        }
                        if (local_count > 16384) return error.UnsupportedFeature;
                        const code_slice = body_slice[br.pos..];
                        const decoded = try decodeFunctionBody(allocator, code_slice);
                        const tidx = if (fi < func_type_indices.items.len) func_type_indices.items[fi] else 0;
                        try funcs_list.append(allocator, .{
                            .type_idx = tidx,
                            .local_count = @intCast(local_count),
                            .ops = decoded.ops,
                            .br_targets = decoded.br_targets,
                        });
                    }
                },
                11 => data_bytes = sec_payload,
                else => {},
            }
        }

        const types_owned = try types_list.toOwnedSlice(allocator);
        errdefer allocator.free(types_owned);
        const imports_owned = try imports_list.toOwnedSlice(allocator);
        errdefer allocator.free(imports_owned);
        const funcs_owned = try funcs_list.toOwnedSlice(allocator);
        errdefer {
            for (funcs_owned) |fn_item| {
                allocator.free(fn_item.ops);
                allocator.free(fn_item.br_targets);
            }
            allocator.free(funcs_owned);
        }
        const exports_owned = try exports_list.toOwnedSlice(allocator);
        errdefer allocator.free(exports_owned);
        const globals_owned = try globals_list.toOwnedSlice(allocator);
        errdefer allocator.free(globals_owned);
        var table_owned = try table_list.toOwnedSlice(allocator);
        errdefer allocator.free(table_owned);

        const eval_stack = try allocator.alloc(u64, limits.max_eval_stack);
        errdefer allocator.free(eval_stack);
        @memset(eval_stack, 0);

        const ctrl_stack = try allocator.alloc(CtrlFrame, limits.max_ctrl_stack);
        errdefer allocator.free(ctrl_stack);

        var seg_list = std.ArrayListUnmanaged([]const u8).empty;
        errdefer seg_list.deinit(allocator);

        var inst = WasmInstance{
            .allocator = allocator,
            .wasm_bytes = wasm_bytes,
            .types = types_owned,
            .imports = imports_owned,
            .funcs = funcs_owned,
            .exports = exports_owned,
            .globals = globals_owned,
            .table = table_owned,
            .data_segments = &.{},
            .limits = limits,
            .mem_max_pages = @max(init_pages, max_pages),
            .steps_per_call = limits.steps_per_call,
            .steps_left = limits.steps_per_call,
            .host_ctx = host_ctx,
            .import_fn = import_fn,
            .eval_stack = eval_stack,
            .ctrl_stack = ctrl_stack,
        };
        errdefer inst.mem.deinit(allocator);

        // Load-time static validation of all defined functions
        for (funcs_owned) |*fn_item| {
            fn_item.max_stack = try validateFunctionOps(&inst, fn_item);
        }

        const init_bytes = @as(usize, @min(init_pages, inst.mem_max_pages)) * 65536;
        try inst.mem.resize(allocator, init_bytes);
        @memset(inst.mem.items, 0);

        if (elem_bytes) |eb| {
            var er = Reader{ .data = eb };
            const ec = try er.readUleb();
            for (0..ec) |_| {
                const flags = try er.readUleb();
                switch (flags) {
                    0 => {
                        const off_v = try readInitExpr(&er, inst.globals);
                        const off_i: usize = @intCast(@max(0, try off_v.asI32()));
                        const n = try er.readUleb();
                        if (off_i + n > table_owned.len) {
                            const grow = (off_i + n) - table_owned.len;
                            var tl = std.ArrayListUnmanaged(?u32).fromOwnedSlice(table_owned);
                            try tl.appendNTimes(allocator, null, grow);
                            table_owned = try tl.toOwnedSlice(allocator);
                            inst.table = table_owned;
                        }
                        for (0..n) |i| {
                            const fidx = try er.readUleb();
                            if (off_i + i < table_owned.len) {
                                table_owned[off_i + i] = fidx;
                            }
                        }
                    },
                    1, 3 => {
                        _ = try er.readByte(); // elemkind
                        const n = try er.readUleb();
                        for (0..n) |_| _ = try er.readUleb();
                    },
                    2 => {
                        _ = try er.readUleb(); // tableidx
                        const off_v = try readInitExpr(&er, inst.globals);
                        const off_i: usize = @intCast(@max(0, try off_v.asI32()));
                        _ = try er.readByte(); // elemkind
                        const n = try er.readUleb();
                        for (0..n) |i| {
                            const fidx = try er.readUleb();
                            if (off_i + i < table_owned.len) {
                                table_owned[off_i + i] = fidx;
                            }
                        }
                    },
                    4 => {
                        const off_v = try readInitExpr(&er, inst.globals);
                        const off_i: usize = @intCast(@max(0, try off_v.asI32()));
                        const n = try er.readUleb();
                        for (0..n) |i| {
                            const ev = try readInitExpr(&er, inst.globals);
                            if (off_i + i < table_owned.len) {
                                const fv = @as(u32, @truncate(ev.encode()));
                                table_owned[off_i + i] = fv;
                            }
                        }
                    },
                    5, 7 => {
                        _ = try er.readByte();
                        const n = try er.readUleb();
                        for (0..n) |_| _ = try readInitExpr(&er, inst.globals);
                    },
                    6 => {
                        _ = try er.readUleb();
                        _ = try readInitExpr(&er, inst.globals);
                        _ = try er.readByte();
                        const n = try er.readUleb();
                        for (0..n) |_| _ = try readInitExpr(&er, inst.globals);
                    },
                    else => return error.UnsupportedFeature,
                }
            }
        }

        if (data_bytes) |db| {
            var dr = Reader{ .data = db };
            const dc = try dr.readUleb();
            for (0..dc) |_| {
                const flags = try dr.readUleb();
                if (flags == 0 or flags == 2) {
                    if (flags == 2) _ = try dr.readUleb();
                    const off_v = try readInitExpr(&dr, inst.globals);
                    const addr: u32 = @bitCast(try off_v.asI32());
                    const seg = try dr.readName();
                    const off = try inst.checkMem(addr, seg.len);
                    @memcpy(inst.mem.items[off .. off + seg.len], seg);
                    try seg_list.append(allocator, seg);
                } else if (flags == 1) {
                    const seg = try dr.readName();
                    try seg_list.append(allocator, seg);
                } else {
                    const seg = try dr.readName();
                    try seg_list.append(allocator, seg);
                }
            }
        }
        inst.data_segments = try seg_list.toOwnedSlice(allocator);

        if (start_sec_func) |sf| {
            inst.steps_left = inst.steps_per_call;
            _ = try callFunction(&inst, sf, &.{}, 0, 0);
        }

        return inst;
    }

    pub fn deinit(self: *WasmInstance) void {
        self.allocator.free(self.data_segments);
        self.allocator.free(self.ctrl_stack);
        self.allocator.free(self.eval_stack);
        self.mem.deinit(self.allocator);
        self.allocator.free(self.table);
        self.allocator.free(self.globals);
        self.allocator.free(self.exports);
        for (self.funcs) |fn_item| {
            self.allocator.free(fn_item.ops);
            self.allocator.free(fn_item.br_targets);
        }
        self.allocator.free(self.funcs);
        self.allocator.free(self.imports);
        self.allocator.free(self.types);
        self.allocator.free(self.wasm_bytes);
    }

    pub fn findExport(self: *const WasmInstance, name: []const u8) ?u32 {
        for (self.exports) |ex| {
            if (ex.kind == 0 and std.mem.eql(u8, ex.name, name)) {
                return ex.idx;
            }
        }
        return null;
    }

    pub fn findExportGlobal(self: *const WasmInstance, name: []const u8) ?u64 {
        for (self.exports) |ex| {
            if (ex.kind == 3 and std.mem.eql(u8, ex.name, name) and ex.idx < self.globals.len) {
                return self.globals[ex.idx];
            }
        }
        return null;
    }

    pub fn callExport(self: *WasmInstance, name: []const u8, args: []const Value) WasmError!?Value {
        const fidx = self.findExport(name) orelse return error.MissingExport;
        return self.callFuncIndex(fidx, args);
    }

    pub fn callFuncIndex(self: *WasmInstance, fidx: u32, args: []const Value) WasmError!?Value {
        self.exited = false;
        self.steps_left = self.steps_per_call;
        return callFunction(self, fidx, args, 0, 0);
    }

    pub fn callTable(self: *WasmInstance, table_idx: u32, args: []const Value) WasmError!?Value {
        if (table_idx >= self.table.len) return error.TrapUnreachable;
        const fidx = self.table[table_idx] orelse return error.TrapUnreachable;
        return self.callFuncIndex(fidx, args);
    }

    pub fn checkMem(self: *const WasmInstance, addr: u64, size: u64) WasmError!usize {
        const end_u64 = addr +% size;
        if (end_u64 < addr or end_u64 > self.mem.items.len) return error.OutOfMemoryBounds;
        return @intCast(addr);
    }

    pub fn readSlice(self: *const WasmInstance, addr: u32, len: u32) WasmError![]const u8 {
        const off = try self.checkMem(addr, len);
        return self.mem.items[off .. off + len];
    }

    pub fn writeSlice(self: *WasmInstance, addr: u32, bytes: []const u8) WasmError!void {
        const off = try self.checkMem(addr, bytes.len);
        if (bytes.len > 0) @memcpy(self.mem.items[off .. off + bytes.len], bytes);
    }

    pub fn writeBytes(self: *WasmInstance, addr: u32, src: []const u8) WasmError!void {
        return self.writeSlice(addr, src);
    }

    pub fn readU32(self: *const WasmInstance, addr: u32) WasmError!u32 {
        const off = try self.checkMem(addr, 4);
        return std.mem.readInt(u32, self.mem.items[off..][0..4], .little);
    }

    pub fn writeU32(self: *WasmInstance, addr: u32, val: u32) WasmError!void {
        const off = try self.checkMem(addr, 4);
        std.mem.writeInt(u32, self.mem.items[off..][0..4], val, .little);
    }

    pub fn readU64(self: *const WasmInstance, addr: u32) WasmError!u64 {
        const off = try self.checkMem(addr, 8);
        return std.mem.readInt(u64, self.mem.items[off..][0..8], .little);
    }

    pub fn writeU64(self: *WasmInstance, addr: u32, val: u64) WasmError!void {
        const off = try self.checkMem(addr, 8);
        std.mem.writeInt(u64, self.mem.items[off..][0..8], val, .little);
    }

    pub fn readCString(self: *const WasmInstance, addr: u32, max_len: u32) WasmError![]const u8 {
        const avail: u32 = if (addr < self.mem.items.len)
            @intCast(@min(@as(usize, max_len), self.mem.items.len - addr))
        else
            return error.OutOfMemoryBounds;
        const slice = self.mem.items[addr .. addr + avail];
        const nul = std.mem.indexOfScalar(u8, slice, 0) orelse slice.len;
        return slice[0..nul];
    }

    inline fn blockArity(self: *const WasmInstance, bt: i64) struct { params: usize, results: usize } {
        if (bt == -0x40) return .{ .params = 0, .results = 0 };
        if (bt < 0) return .{ .params = 0, .results = 1 };
        const tidx: usize = @intCast(bt);
        if (tidx < self.types.len) {
            return .{ .params = self.types[tidx].param_len, .results = self.types[tidx].result_len };
        }
        return .{ .params = 0, .results = 0 };
    }
};

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readByte(self: *Reader) WasmError!u8 {
        if (self.pos >= self.data.len) return error.UnexpectedEof;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn readBytes(self: *Reader, n: usize) WasmError![]const u8 {
        if (self.pos + n > self.data.len) return error.UnexpectedEof;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    fn readUleb(self: *Reader) WasmError!u32 {
        var result: u32 = 0;
        var shift: u5 = 0;
        for (0..5) |_| {
            const b = try self.readByte();
            result |= @as(u32, b & 0x7F) << shift;
            if ((b & 0x80) == 0) return result;
            if (shift <= 21) shift += 7;
        }
        return error.UnsupportedFeature;
    }

    inline fn readUlebOrFrom(_: *Reader, sr: *Reader) WasmError!u32 {
        return sr.readUleb();
    }

    fn readSleb32(self: *Reader) WasmError!i32 {
        var result: i32 = 0;
        var shift: u6 = 0;
        var b: u8 = 0;
        for (0..5) |_| {
            b = try self.readByte();
            result |= @as(i32, b & 0x7F) << @intCast(shift);
            shift += 7;
            if ((b & 0x80) == 0) break;
        }
        if (shift < 32 and (b & 0x40) != 0) {
            result |= (@as(i32, -1) << @intCast(shift));
        }
        return result;
    }

    fn readSleb64(self: *Reader) WasmError!i64 {
        var result: i64 = 0;
        var shift: u7 = 0;
        var b: u8 = 0;
        for (0..10) |_| {
            b = try self.readByte();
            result |= @as(i64, b & 0x7F) << @intCast(shift);
            shift += 7;
            if ((b & 0x80) == 0) break;
        }
        if (shift < 64 and (b & 0x40) != 0) {
            result |= (@as(i64, -1) << @intCast(shift));
        }
        return result;
    }

    fn readName(self: *Reader) WasmError![]const u8 {
        const len = try self.readUleb();
        return self.readBytes(len);
    }

    fn readLimits(self: *Reader) WasmError!struct { min: u32, max: ?u32 } {
        const flag = try self.readByte();
        const min = try self.readUleb();
        const max = if ((flag & 0x01) != 0) try self.readUleb() else null;
        return .{ .min = min, .max = max };
    }
};

fn readInitExpr(r: *Reader, globals: []const u64) WasmError!Value {
    var stack: [8]Value = undefined;
    var sp: usize = 0;
    while (true) {
        const op = try r.readByte();
        switch (op) {
            0x0B => return if (sp > 0) stack[sp - 1] else .{ .i32 = 0 },
            0x41 => {
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = .{ .i32 = try r.readSleb32() };
                sp += 1;
            },
            0x42 => {
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = .{ .i64 = try r.readSleb64() };
                sp += 1;
            },
            0x43 => {
                if (sp >= stack.len) return error.StackOverflow;
                const bs = try r.readBytes(4);
                stack[sp] = .{ .f32 = @bitCast(std.mem.readInt(u32, bs[0..4], .little)) };
                sp += 1;
            },
            0x44 => {
                if (sp >= stack.len) return error.StackOverflow;
                const bs = try r.readBytes(8);
                stack[sp] = .{ .f64 = @bitCast(std.mem.readInt(u64, bs[0..8], .little)) };
                sp += 1;
            },
            0x23 => {
                if (sp >= stack.len) return error.StackOverflow;
                const gidx = try r.readUleb();
                const raw = if (gidx < globals.len) globals[gidx] else 0;
                stack[sp] = .{ .i64 = @bitCast(raw) };
                sp += 1;
            },
            0x6A => {
                if (sp < 2) return error.StackUnderflow;
                sp -= 1;
                const b: i32 = @bitCast(@as(u32, @truncate(stack[sp].encode())));
                const a: i32 = @bitCast(@as(u32, @truncate(stack[sp - 1].encode())));
                stack[sp - 1] = .{ .i32 = a +% b };
            },
            0x6B => {
                if (sp < 2) return error.StackUnderflow;
                sp -= 1;
                const b: i32 = @bitCast(@as(u32, @truncate(stack[sp].encode())));
                const a: i32 = @bitCast(@as(u32, @truncate(stack[sp - 1].encode())));
                stack[sp - 1] = .{ .i32 = a -% b };
            },
            0xD0 => {
                _ = try r.readByte();
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = .{ .i32 = 0 };
                sp += 1;
            },
            0xD2 => {
                const fidx = try r.readUleb();
                if (sp >= stack.len) return error.StackOverflow;
                stack[sp] = .{ .i32 = @bitCast(fidx) };
                sp += 1;
            },
            else => return error.UnsupportedFeature,
        }
    }
}

fn decodeFunctionBody(allocator: std.mem.Allocator, code: []const u8) WasmError!struct {
    ops: []const DecodedOp,
    br_targets: []const u32,
} {
    var ops = std.ArrayListUnmanaged(DecodedOp).empty;
    errdefer ops.deinit(allocator);
    var br_targets = std.ArrayListUnmanaged(u32).empty;
    errdefer br_targets.deinit(allocator);
    var open_stack = std.ArrayListUnmanaged(u32).empty;
    defer open_stack.deinit(allocator);

    var r = Reader{ .data = code };
    while (r.pos < code.len) {
        const op_idx: u32 = @intCast(ops.items.len);
        const op = try r.readByte();
        var dec = DecodedOp{ .op = op };

        switch (op) {
            0x02, 0x03, 0x04 => {
                const bt = try r.readSleb64();
                if (bt < std.math.minInt(i32) or bt > std.math.maxInt(i32)) return error.UnsupportedFeature;
                const bt_u32: u32 = @bitCast(@as(i32, @intCast(bt)));
                dec.imm = @as(u64, bt_u32) << 32;
                try open_stack.append(allocator, op_idx);
            },
            0x05 => {},
            0x0B => {
                if (open_stack.items.len > 0) {
                    const blk_idx = open_stack.pop().?;
                    ops.items[blk_idx].imm = (ops.items[blk_idx].imm & 0xFFFF_FFFF_0000_0000) | @as(u64, op_idx);
                }
            },
            0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24, 0xD0, 0xD2 => {
                dec.imm = try r.readUleb();
            },
            0x0E => {
                const cnt = try r.readUleb();
                const start_i: u32 = @intCast(br_targets.items.len);
                for (0..cnt + 1) |_| {
                    try br_targets.append(allocator, try r.readUleb());
                }
                dec.imm = start_i;
                dec.aux = cnt;
            },
            0x11 => {
                dec.imm = try r.readUleb();
                _ = try r.readUleb();
            },
            0x1C => {
                const cnt = try r.readUleb();
                _ = try r.readBytes(cnt);
            },
            0x28...0x3E => {
                _ = try r.readUleb();
                dec.imm = try r.readUleb();
            },
            0x3F, 0x40 => _ = try r.readByte(),
            0x41 => dec.imm = @as(u32, @bitCast(try r.readSleb32())),
            0x42 => dec.imm = @bitCast(try r.readSleb64()),
            0x43 => {
                const bs = try r.readBytes(4);
                dec.imm = std.mem.readInt(u32, bs[0..4], .little);
            },
            0x44 => {
                const bs = try r.readBytes(8);
                dec.imm = std.mem.readInt(u64, bs[0..8], .little);
            },
            0xFC => {
                const sub = try r.readUleb();
                dec.sub = @intCast(@min(sub, 255));
                switch (sub) {
                    8 => {
                        dec.aux = try r.readUleb(); // data segment index
                        _ = try r.readByte();
                    },
                    9, 13 => {
                        dec.aux = try r.readUleb(); // segment index (data.drop / elem.drop)
                    },
                    10, 14 => {
                        _ = try r.readByte();
                        _ = try r.readByte();
                    },
                    11 => _ = try r.readByte(),
                    12 => {
                        dec.aux = try r.readUleb();
                        _ = try r.readUleb();
                    },
                    else => {},
                }
            },
            else => {},
        }
        try ops.append(allocator, dec);
    }

    open_stack.clearRetainingCapacity();
    for (ops.items, 0..) |*dop, i| {
        const idx: u32 = @intCast(i);
        switch (dop.op) {
            0x02, 0x03, 0x04 => try open_stack.append(allocator, idx),
            0x05 => {
                if (open_stack.items.len > 0) {
                    const if_idx = open_stack.items[open_stack.items.len - 1];
                    ops.items[if_idx].aux = idx; // full u32 else_pc!
                    dop.aux = ops.items[if_idx].imm32();
                }
            },
            0x0B => {
                if (open_stack.items.len > 0) _ = open_stack.pop();
            },
            else => {},
        }
    }

    return .{
        .ops = try ops.toOwnedSlice(allocator),
        .br_targets = try br_targets.toOwnedSlice(allocator),
    };
}

/// Load-time static validator: checks all local/global/func/type indices and
/// computes upper-bound operand stack depth (`max_stack`) so the hot loop can
/// elide per-instruction `sp` and index bounds checks.
fn validateFunctionOps(inst: *const WasmInstance, f: *const WasmDefFunc) WasmError!u16 {
    if (f.type_idx >= inst.types.len) return error.InvalidType;
    const sig = inst.types[f.type_idx];
    const total_locals: usize = sig.param_len + f.local_count;
    const total_funcs: usize = inst.imports.len + inst.funcs.len;

    var max_sp: usize = 16;
    var cur_sp: usize = 0;

    for (f.ops) |dop| {
        switch (dop.op) {
            0x20, 0x21, 0x22 => {
                if (dop.imm32() >= total_locals) return error.InvalidType;
                if (dop.op == 0x20) cur_sp += 1 else if (dop.op == 0x21 and cur_sp > 0) cur_sp -= 1;
            },
            0x23, 0x24 => {
                if (dop.imm32() >= inst.globals.len) return error.InvalidType;
                if (dop.op == 0x23) cur_sp += 1 else if (cur_sp > 0) cur_sp -= 1;
            },
            0x10 => {
                const fidx = dop.imm32();
                if (fidx >= total_funcs) return error.InvalidType;
                const tidx = if (fidx < inst.imports.len)
                    inst.imports[fidx].type_idx
                else
                    inst.funcs[fidx - inst.imports.len].type_idx;
                if (tidx >= inst.types.len) return error.InvalidType;
                const csig = inst.types[tidx];
                if (csig.param_len > 32) return error.UnsupportedFeature;
                cur_sp = (cur_sp -| csig.param_len) + csig.result_len;
            },
            0x11 => {
                const tidx = dop.imm32();
                if (tidx >= inst.types.len) return error.InvalidType;
                const csig = inst.types[tidx];
                if (csig.param_len > 32) return error.UnsupportedFeature;
                cur_sp = (cur_sp -| (csig.param_len + 1)) + csig.result_len;
            },
            0x3F, 0x41, 0x42, 0x43, 0x44 => cur_sp += 1,
            0x1A, 0x04, 0x0D, 0x0E, 0x36...0x3E => cur_sp -|= 1,
            0x1B, 0x1C => cur_sp -|= 2,
            0x46...0x4F, 0x51...0x5A, 0x5B...0x60, 0x61...0x66, 0x6A...0x78, 0x7C...0x8A, 0x92...0x98, 0xA0...0xA6 => cur_sp -|= 1,
            else => {},
        }
        if (cur_sp > max_sp) max_sp = cur_sp;
    }
    return @intCast(@min(max_sp + 64, 32768));
}

// ============================================================================
// Tail-Call Threaded Execution Context & Dispatch Table
// ============================================================================

const is_wasm_host = @import("builtin").cpu.arch.isWasm();

const ExecCtx = struct {
    rt: *WasmInstance,
    f: *const WasmDefFunc,
    sig: FuncSig,
    ops: []const DecodedOp,
    locals: []u64,
    stack_base: usize,
    ctrl_base: usize,
    cp: usize,
    next_pc: usize = 0,
    next_sp: usize = 0,
    running: bool = false,
    result: ?Value = null,
    err: ?WasmError = null,
};

const OpHandler = *const fn (ctx: *ExecCtx, pc: usize, sp: usize) void;

inline fn fail(ctx: *ExecCtx, err: WasmError) void {
    ctx.err = err;
    ctx.running = false;
}

inline fn dispatchNext(ctx: *ExecCtx, pc: usize, sp: usize) void {
    if (pc >= ctx.ops.len or ctx.rt.exited) {
        ctx.running = false;
        return;
    }
    if (comptime is_wasm_host) {
        ctx.next_pc = pc;
        ctx.next_sp = sp;
        ctx.running = true;
    } else {
        const op = ctx.ops[pc].op;
        @call(.always_tail, op_table[op], .{ ctx, pc, sp });
    }
}

fn opUnreachable(ctx: *ExecCtx, _: usize, _: usize) void {
    ctx.err = error.TrapUnreachable;
}

fn opUnsupported(ctx: *ExecCtx, _: usize, _: usize) void {
    ctx.err = error.UnsupportedFeature;
}

fn opNop(ctx: *ExecCtx, pc: usize, sp: usize) void {
    dispatchNext(ctx, pc + 1, sp);
}

fn opBlock(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const dop = ctx.ops[pc];
    const ba = ctx.rt.blockArity(dop.blockType());
    if (ctx.cp >= ctx.rt.ctrl_stack.len) return fail(ctx, error.StackOverflow);
    ctx.rt.ctrl_stack[ctx.cp] = .{
        .kind = .block,
        .start_pc = @intCast(pc + 1),
        .else_pc = 0,
        .end_pc = dop.imm32(),
        .stack_height = sp - ba.params,
        .arity = ba.results,
        .param_arity = ba.params,
    };
    ctx.cp += 1;
    dispatchNext(ctx, pc + 1, sp);
}

fn opLoop(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const dop = ctx.ops[pc];
    const ba = ctx.rt.blockArity(dop.blockType());
    if (ctx.cp >= ctx.rt.ctrl_stack.len) return fail(ctx, error.StackOverflow);
    ctx.rt.ctrl_stack[ctx.cp] = .{
        .kind = .loop,
        .start_pc = @intCast(pc + 1),
        .else_pc = 0,
        .end_pc = dop.imm32(),
        .stack_height = sp - ba.params,
        .arity = ba.results,
        .param_arity = ba.params,
    };
    ctx.cp += 1;
    dispatchNext(ctx, pc + 1, sp);
}

fn opIf(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const dop = ctx.ops[pc];
    const ba = ctx.rt.blockArity(dop.blockType());
    if (sp_in <= ctx.stack_base) return fail(ctx, error.StackUnderflow);
    const sp = sp_in - 1;
    const cond: i32 = @bitCast(@as(u32, @truncate(ctx.rt.eval_stack[sp])));
    const else_pc: u32 = dop.aux;
    const end_pc: u32 = dop.imm32();
    if (cond != 0) {
        if (ctx.cp >= ctx.rt.ctrl_stack.len) return fail(ctx, error.StackOverflow);
        ctx.rt.ctrl_stack[ctx.cp] = .{
            .kind = .if_block,
            .start_pc = @intCast(pc + 1),
            .else_pc = else_pc,
            .end_pc = end_pc,
            .stack_height = sp - ba.params,
            .arity = ba.results,
            .param_arity = ba.params,
        };
        ctx.cp += 1;
        dispatchNext(ctx, pc + 1, sp);
    } else if (else_pc != 0) {
        if (ctx.cp >= ctx.rt.ctrl_stack.len) return fail(ctx, error.StackOverflow);
        ctx.rt.ctrl_stack[ctx.cp] = .{
            .kind = .block,
            .start_pc = else_pc + 1,
            .else_pc = 0,
            .end_pc = end_pc,
            .stack_height = sp - ba.params,
            .arity = ba.results,
            .param_arity = ba.params,
        };
        ctx.cp += 1;
        dispatchNext(ctx, else_pc + 1, sp);
    } else {
        dispatchNext(ctx, end_pc + 1, sp);
    }
}

fn opElse(ctx: *ExecCtx, _: usize, sp: usize) void {
    if (ctx.cp > ctx.ctrl_base) {
        const frame = ctx.rt.ctrl_stack[ctx.cp - 1];
        ctx.cp -= 1;
        dispatchNext(ctx, frame.end_pc + 1, sp);
    }
}

fn opEnd(ctx: *ExecCtx, pc: usize, sp: usize) void {
    if (ctx.cp == ctx.ctrl_base + 1) {
        if (ctx.sig.result_len > 0) {
            if (sp <= ctx.stack_base) return fail(ctx, error.StackUnderflow);
            ctx.result = Value.decode(ctx.sig.results[0], ctx.rt.eval_stack[sp - 1]);
        }
        return;
    }
    ctx.cp -= 1;
    dispatchNext(ctx, pc + 1, sp);
}

fn opBranch(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const dop = ctx.ops[pc];
    var sp = sp_in;
    var depth: usize = 0;
    var do_branch = true;
    if (dop.op == 0x0C) {
        depth = dop.imm32();
    } else if (dop.op == 0x0D) {
        depth = dop.imm32();
        if (sp <= ctx.stack_base) return fail(ctx, error.StackUnderflow);
        sp -= 1;
        do_branch = @as(u32, @truncate(ctx.rt.eval_stack[sp])) != 0;
    } else {
        if (sp <= ctx.stack_base) return fail(ctx, error.StackUnderflow);
        sp -= 1;
        const idx: u32 = @truncate(ctx.rt.eval_stack[sp]);
        const cnt: u32 = dop.aux;
        const start_i: usize = dop.imm32();
        depth = if (idx < cnt) ctx.f.br_targets[start_i + idx] else ctx.f.br_targets[start_i + cnt];
    }
    if (!do_branch) return dispatchNext(ctx, pc + 1, sp);

    if (depth >= ctx.cp - ctx.ctrl_base) return fail(ctx, error.StackUnderflow);
    const target_idx = ctx.cp - 1 - depth;
    const target = ctx.rt.ctrl_stack[target_idx];
    const keep_n = if (target.kind == .loop) target.param_arity else target.arity;
    if (target.stack_height + keep_n > ctx.rt.limits.max_eval_stack) return fail(ctx, error.StackOverflow);
    if (keep_n > 0) {
        if (sp < ctx.stack_base + keep_n) return fail(ctx, error.StackUnderflow);
        for (0..keep_n) |k| {
            ctx.rt.eval_stack[target.stack_height + k] = ctx.rt.eval_stack[sp - keep_n + k];
        }
    }
    sp = target.stack_height + keep_n;
    if (target_idx == ctx.ctrl_base) {
        if (ctx.sig.result_len > 0) {
            if (sp <= ctx.stack_base) return fail(ctx, error.StackUnderflow);
            ctx.result = Value.decode(ctx.sig.results[0], ctx.rt.eval_stack[sp - 1]);
        }
        return;
    }
    if (target.kind == .loop) {
        if (ctx.rt.steps_left == 0) return fail(ctx, error.StepLimitExceeded);
        ctx.rt.steps_left -= 1;
        ctx.cp = target_idx + 1;
        dispatchNext(ctx, target.start_pc, sp);
    } else {
        ctx.cp = target_idx;
        dispatchNext(ctx, target.end_pc + 1, sp);
    }
}

fn opReturn(ctx: *ExecCtx, _: usize, sp: usize) void {
    if (ctx.sig.result_len > 0) {
        if (sp <= ctx.stack_base) return fail(ctx, error.StackUnderflow);
        ctx.result = Value.decode(ctx.sig.results[0], ctx.rt.eval_stack[sp - 1]);
    }
}

fn opCall(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    if (ctx.rt.steps_left == 0) return fail(ctx, error.StepLimitExceeded);
    ctx.rt.steps_left -= 1;
    const dop = ctx.ops[pc];
    var sp = sp_in;
    var target_func: u32 = 0;
    if (dop.op == 0x10) {
        target_func = dop.imm32();
    } else {
        if (sp <= ctx.stack_base) return fail(ctx, error.StackUnderflow);
        sp -= 1;
        const elem_i: u32 = @truncate(ctx.rt.eval_stack[sp]);
        if (elem_i >= ctx.rt.table.len) return fail(ctx, error.TrapUnreachable);
        target_func = ctx.rt.table[elem_i] orelse return fail(ctx, error.TrapUnreachable);
        if (target_func >= ctx.rt.imports.len + ctx.rt.funcs.len) return fail(ctx, error.InvalidType);
    }
    const target_type_idx = if (target_func < ctx.rt.imports.len)
        ctx.rt.imports[target_func].type_idx
    else
        ctx.rt.funcs[target_func - ctx.rt.imports.len].type_idx;
    if (target_type_idx >= ctx.rt.types.len) return fail(ctx, error.InvalidType);
    const csig = ctx.rt.types[target_type_idx];
    if (sp < ctx.stack_base + csig.param_len) return fail(ctx, error.StackUnderflow);
    const arg_start = sp - csig.param_len;
    var cargs: [32]Value = undefined;
    for (0..csig.param_len) |ai| {
        cargs[ai] = Value.decode(csig.params[ai], ctx.rt.eval_stack[arg_start + ai]);
    }
    sp = arg_start;
    const ret_opt = callFunction(ctx.rt, target_func, cargs[0..csig.param_len], sp, ctx.cp) catch |err| {
        ctx.err = err;
        return;
    };
    if (ret_opt) |ret| {
        ctx.rt.eval_stack[sp] = ret.encode();
        sp += 1;
    }
    dispatchNext(ctx, pc + 1, sp);
}

fn opDrop(ctx: *ExecCtx, pc: usize, sp: usize) void {
    dispatchNext(ctx, pc + 1, sp - 1);
}

fn opSelect(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 3;
    const c_val: i32 = @bitCast(@as(u32, @truncate(ctx.rt.eval_stack[sp + 2])));
    ctx.rt.eval_stack[sp] = if (c_val != 0) ctx.rt.eval_stack[sp] else ctx.rt.eval_stack[sp + 1];
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opLocalGet(ctx: *ExecCtx, pc: usize, sp: usize) void {
    ctx.rt.eval_stack[sp] = ctx.locals[ctx.ops[pc].imm32()];
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opLocalSet(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 1;
    ctx.locals[ctx.ops[pc].imm32()] = ctx.rt.eval_stack[sp];
    dispatchNext(ctx, pc + 1, sp);
}

fn opLocalTee(ctx: *ExecCtx, pc: usize, sp: usize) void {
    ctx.locals[ctx.ops[pc].imm32()] = ctx.rt.eval_stack[sp - 1];
    dispatchNext(ctx, pc + 1, sp);
}

fn opGlobalGet(ctx: *ExecCtx, pc: usize, sp: usize) void {
    ctx.rt.eval_stack[sp] = ctx.rt.globals[ctx.ops[pc].imm32()];
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opGlobalSet(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 1;
    ctx.rt.globals[ctx.ops[pc].imm32()] = ctx.rt.eval_stack[sp];
    dispatchNext(ctx, pc + 1, sp);
}

fn opMemLoad(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const dop = ctx.ops[pc];
    const sp = sp_in - 1;
    const base: u32 = @truncate(ctx.rt.eval_stack[sp]);
    const addr: u64 = @as(u64, base) + @as(u64, dop.imm32());
    const rt = ctx.rt;
    const raw: u64 = switch (dop.op) {
        0x28, 0x2A => blk: {
            const o = rt.checkMem(addr, 4) catch |err| return fail(ctx, err);
            break :blk std.mem.readInt(u32, rt.mem.items[o..][0..4], .little);
        },
        0x29, 0x2B => blk: {
            const o = rt.checkMem(addr, 8) catch |err| return fail(ctx, err);
            break :blk std.mem.readInt(u64, rt.mem.items[o..][0..8], .little);
        },
        0x2C => blk: {
            const o = rt.checkMem(addr, 1) catch |err| return fail(ctx, err);
            const sb: i8 = @bitCast(rt.mem.items[o]);
            break :blk @as(u32, @bitCast(@as(i32, sb)));
        },
        0x2D, 0x31 => blk: {
            const o = rt.checkMem(addr, 1) catch |err| return fail(ctx, err);
            break :blk rt.mem.items[o];
        },
        0x2E => blk: {
            const o = rt.checkMem(addr, 2) catch |err| return fail(ctx, err);
            const s16: i32 = std.mem.readInt(i16, rt.mem.items[o..][0..2], .little);
            break :blk @as(u32, @bitCast(s16));
        },
        0x2F, 0x33 => blk: {
            const o = rt.checkMem(addr, 2) catch |err| return fail(ctx, err);
            break :blk std.mem.readInt(u16, rt.mem.items[o..][0..2], .little);
        },
        0x30 => blk: {
            const o = rt.checkMem(addr, 1) catch |err| return fail(ctx, err);
            const sb: i8 = @bitCast(rt.mem.items[o]);
            break :blk @bitCast(@as(i64, sb));
        },
        0x32 => blk: {
            const o = rt.checkMem(addr, 2) catch |err| return fail(ctx, err);
            const s16: i64 = std.mem.readInt(i16, rt.mem.items[o..][0..2], .little);
            break :blk @bitCast(s16);
        },
        0x34 => blk: {
            const o = rt.checkMem(addr, 4) catch |err| return fail(ctx, err);
            const s32: i64 = std.mem.readInt(i32, rt.mem.items[o..][0..4], .little);
            break :blk @bitCast(s32);
        },
        0x35 => blk: {
            const o = rt.checkMem(addr, 4) catch |err| return fail(ctx, err);
            break :blk std.mem.readInt(u32, rt.mem.items[o..][0..4], .little);
        },
        else => return fail(ctx, error.UnsupportedFeature),
    };
    rt.eval_stack[sp] = raw;
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opMemStore(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const dop = ctx.ops[pc];
    const sp = sp_in - 2;
    const base: u32 = @truncate(ctx.rt.eval_stack[sp]);
    const addr: u64 = @as(u64, base) + @as(u64, dop.imm32());
    const raw = ctx.rt.eval_stack[sp + 1];
    const rt = ctx.rt;
    switch (dop.op) {
        0x36, 0x38, 0x3E => {
            const o = rt.checkMem(addr, 4) catch |err| return fail(ctx, err);
            std.mem.writeInt(u32, rt.mem.items[o..][0..4], @truncate(raw), .little);
        },
        0x37, 0x39 => {
            const o = rt.checkMem(addr, 8) catch |err| return fail(ctx, err);
            std.mem.writeInt(u64, rt.mem.items[o..][0..8], raw, .little);
        },
        0x3A, 0x3C => {
            const o = rt.checkMem(addr, 1) catch |err| return fail(ctx, err);
            rt.mem.items[o] = @truncate(raw);
        },
        0x3B, 0x3D => {
            const o = rt.checkMem(addr, 2) catch |err| return fail(ctx, err);
            std.mem.writeInt(u16, rt.mem.items[o..][0..2], @truncate(raw), .little);
        },
        else => {},
    }
    dispatchNext(ctx, pc + 1, sp);
}

fn opMemSize(ctx: *ExecCtx, pc: usize, sp: usize) void {
    ctx.rt.eval_stack[sp] = @intCast(ctx.rt.mem.items.len / 65536);
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opMemGrow(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const delta_i: i32 = @bitCast(@as(u32, @truncate(ctx.rt.eval_stack[sp - 1])));
    const old_pages: u32 = @intCast(ctx.rt.mem.items.len / 65536);
    const delta: u32 = @bitCast(delta_i);
    const new_pages = old_pages +| delta;
    if (delta_i < 0 or new_pages > ctx.rt.mem_max_pages) {
        ctx.rt.eval_stack[sp - 1] = @as(u32, @bitCast(@as(i32, -1)));
    } else {
        const add_bytes = @as(usize, delta) * 65536;
        const prev_len = ctx.rt.mem.items.len;
        ctx.rt.mem.resize(ctx.rt.allocator, prev_len + add_bytes) catch return fail(ctx, error.OutOfMemory);
        @memset(ctx.rt.mem.items[prev_len..], 0);
        ctx.rt.eval_stack[sp - 1] = old_pages;
    }
    dispatchNext(ctx, pc + 1, sp);
}

fn opConst(ctx: *ExecCtx, pc: usize, sp: usize) void {
    ctx.rt.eval_stack[sp] = ctx.ops[pc].imm;
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opI32Eqz(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const v: u32 = @truncate(ctx.rt.eval_stack[sp - 1]);
    ctx.rt.eval_stack[sp - 1] = if (v == 0) 1 else 0;
    dispatchNext(ctx, pc + 1, sp);
}

fn opI32Cmp(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 2;
    const ua: u32 = @truncate(ctx.rt.eval_stack[sp]);
    const ub: u32 = @truncate(ctx.rt.eval_stack[sp + 1]);
    const a: i32 = @bitCast(ua);
    const b: i32 = @bitCast(ub);
    const res = switch (ctx.ops[pc].op) {
        0x46 => a == b,
        0x47 => a != b,
        0x48 => a < b,
        0x49 => ua < ub,
        0x4A => a > b,
        0x4B => ua > ub,
        0x4C => a <= b,
        0x4D => ua <= ub,
        0x4E => a >= b,
        0x4F => ua >= ub,
        else => false,
    };
    ctx.rt.eval_stack[sp] = if (res) 1 else 0;
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opI64Eqz(ctx: *ExecCtx, pc: usize, sp: usize) void {
    ctx.rt.eval_stack[sp - 1] = if (ctx.rt.eval_stack[sp - 1] == 0) 1 else 0;
    dispatchNext(ctx, pc + 1, sp);
}

fn opI64Cmp(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 2;
    const ua = ctx.rt.eval_stack[sp];
    const ub = ctx.rt.eval_stack[sp + 1];
    const a: i64 = @bitCast(ua);
    const b: i64 = @bitCast(ub);
    const res = switch (ctx.ops[pc].op) {
        0x51 => a == b,
        0x52 => a != b,
        0x53 => a < b,
        0x54 => ua < ub,
        0x55 => a > b,
        0x56 => ua > ub,
        0x57 => a <= b,
        0x58 => ua <= ub,
        0x59 => a >= b,
        0x5A => ua >= ub,
        else => false,
    };
    ctx.rt.eval_stack[sp] = if (res) 1 else 0;
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opF32Cmp(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 2;
    const a: f32 = @bitCast(@as(u32, @truncate(ctx.rt.eval_stack[sp])));
    const b: f32 = @bitCast(@as(u32, @truncate(ctx.rt.eval_stack[sp + 1])));
    const res = switch (ctx.ops[pc].op) {
        0x5B => a == b,
        0x5C => a != b,
        0x5D => a < b,
        0x5E => a > b,
        0x5F => a <= b,
        0x60 => a >= b,
        else => false,
    };
    ctx.rt.eval_stack[sp] = if (res) 1 else 0;
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opF64Cmp(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 2;
    const a: f64 = @bitCast(ctx.rt.eval_stack[sp]);
    const b: f64 = @bitCast(ctx.rt.eval_stack[sp + 1]);
    const res = switch (ctx.ops[pc].op) {
        0x61 => a == b,
        0x62 => a != b,
        0x63 => a < b,
        0x64 => a > b,
        0x65 => a <= b,
        0x66 => a >= b,
        else => false,
    };
    ctx.rt.eval_stack[sp] = if (res) 1 else 0;
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opI32Un(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const ua: u32 = @truncate(ctx.rt.eval_stack[sp - 1]);
    ctx.rt.eval_stack[sp - 1] = switch (ctx.ops[pc].op) {
        0x67 => @clz(ua),
        0x68 => @ctz(ua),
        0x69 => @popCount(ua),
        else => 0,
    };
    dispatchNext(ctx, pc + 1, sp);
}

fn opI32Bin(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 2;
    const ua: u32 = @truncate(ctx.rt.eval_stack[sp]);
    const ub: u32 = @truncate(ctx.rt.eval_stack[sp + 1]);
    const a: i32 = @bitCast(ua);
    const b: i32 = @bitCast(ub);
    const sh: u5 = @intCast(ub & 31);
    const out_i: i32 = switch (ctx.ops[pc].op) {
        0x6A => a +% b,
        0x6B => a -% b,
        0x6C => a *% b,
        0x6D => if (b == 0) return fail(ctx, error.DivideByZero) else if (a == std.math.minInt(i32) and b == -1) a else @divTrunc(a, b),
        0x6E => if (ub == 0) return fail(ctx, error.DivideByZero) else @bitCast(ua / ub),
        0x6F => if (b == 0) return fail(ctx, error.DivideByZero) else if (a == std.math.minInt(i32) and b == -1) 0 else @rem(a, b),
        0x70 => if (ub == 0) return fail(ctx, error.DivideByZero) else @bitCast(ua % ub),
        0x71 => a & b,
        0x72 => a | b,
        0x73 => a ^ b,
        0x74 => @bitCast(ua << sh),
        0x75 => a >> sh,
        0x76 => @bitCast(ua >> sh),
        0x77 => @bitCast(std.math.rotl(u32, ua, sh)),
        0x78 => @bitCast(std.math.rotr(u32, ua, sh)),
        else => 0,
    };
    ctx.rt.eval_stack[sp] = @as(u32, @bitCast(out_i));
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opI64Un(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const ua = ctx.rt.eval_stack[sp - 1];
    ctx.rt.eval_stack[sp - 1] = switch (ctx.ops[pc].op) {
        0x79 => @clz(ua),
        0x7A => @ctz(ua),
        0x7B => @popCount(ua),
        else => 0,
    };
    dispatchNext(ctx, pc + 1, sp);
}

fn opI64Bin(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 2;
    const ua = ctx.rt.eval_stack[sp];
    const ub = ctx.rt.eval_stack[sp + 1];
    const a: i64 = @bitCast(ua);
    const b: i64 = @bitCast(ub);
    const sh: u6 = @intCast(ub & 63);
    const out_i: i64 = switch (ctx.ops[pc].op) {
        0x7C => a +% b,
        0x7D => a -% b,
        0x7E => a *% b,
        0x7F => if (b == 0) return fail(ctx, error.DivideByZero) else if (a == std.math.minInt(i64) and b == -1) a else @divTrunc(a, b),
        0x80 => if (ub == 0) return fail(ctx, error.DivideByZero) else @bitCast(ua / ub),
        0x81 => if (b == 0) return fail(ctx, error.DivideByZero) else if (a == std.math.minInt(i64) and b == -1) 0 else @rem(a, b),
        0x82 => if (ub == 0) return fail(ctx, error.DivideByZero) else @bitCast(ua % ub),
        0x83 => a & b,
        0x84 => a | b,
        0x85 => a ^ b,
        0x86 => @bitCast(ua << sh),
        0x87 => a >> sh,
        0x88 => @bitCast(ua >> sh),
        0x89 => @bitCast(std.math.rotl(u64, ua, sh)),
        0x8A => @bitCast(std.math.rotr(u64, ua, sh)),
        else => 0,
    };
    ctx.rt.eval_stack[sp] = @bitCast(out_i);
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opF32Un(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const v: f32 = @bitCast(@as(u32, @truncate(ctx.rt.eval_stack[sp - 1])));
    const r_f: f32 = switch (ctx.ops[pc].op) {
        0x8B => @abs(v),
        0x8C => -v,
        0x8D => @ceil(v),
        0x8E => @floor(v),
        0x8F => @trunc(v),
        0x90 => @round(v),
        0x91 => @sqrt(v),
        else => v,
    };
    ctx.rt.eval_stack[sp - 1] = @as(u32, @bitCast(r_f));
    dispatchNext(ctx, pc + 1, sp);
}

fn opF32Bin(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 2;
    const a: f32 = @bitCast(@as(u32, @truncate(ctx.rt.eval_stack[sp])));
    const b: f32 = @bitCast(@as(u32, @truncate(ctx.rt.eval_stack[sp + 1])));
    const r_f: f32 = switch (ctx.ops[pc].op) {
        0x92 => a + b,
        0x93 => a - b,
        0x94 => a * b,
        0x95 => a / b,
        0x96 => @min(a, b),
        0x97 => @max(a, b),
        0x98 => std.math.copysign(a, b),
        else => 0,
    };
    ctx.rt.eval_stack[sp] = @as(u32, @bitCast(r_f));
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opF64Un(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const v: f64 = @bitCast(ctx.rt.eval_stack[sp - 1]);
    const r_f: f64 = switch (ctx.ops[pc].op) {
        0x99 => @abs(v),
        0x9A => -v,
        0x9B => @ceil(v),
        0x9C => @floor(v),
        0x9D => @trunc(v),
        0x9E => @round(v),
        0x9F => @sqrt(v),
        else => v,
    };
    ctx.rt.eval_stack[sp - 1] = @bitCast(r_f);
    dispatchNext(ctx, pc + 1, sp);
}

fn opF64Bin(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const sp = sp_in - 2;
    const a: f64 = @bitCast(ctx.rt.eval_stack[sp]);
    const b: f64 = @bitCast(ctx.rt.eval_stack[sp + 1]);
    const r_f: f64 = switch (ctx.ops[pc].op) {
        0xA0 => a + b,
        0xA1 => a - b,
        0xA2 => a * b,
        0xA3 => a / b,
        0xA4 => @min(a, b),
        0xA5 => @max(a, b),
        0xA6 => std.math.copysign(a, b),
        else => 0,
    };
    ctx.rt.eval_stack[sp] = @bitCast(r_f);
    dispatchNext(ctx, pc + 1, sp + 1);
}

fn opConvert(ctx: *ExecCtx, pc: usize, sp: usize) void {
    const raw = ctx.rt.eval_stack[sp - 1];
    ctx.rt.eval_stack[sp - 1] = switch (ctx.ops[pc].op) {
        0xA7, 0xAD, 0xBC, 0xBE => @as(u32, @truncate(raw)),
        0xA8 => blk: {
            const v: f32 = @bitCast(@as(u32, @truncate(raw)));
            if (std.math.isNan(v) or v >= 2147483648.0 or v < -2147483648.0) return fail(ctx, error.TrapUnreachable);
            break :blk @as(u32, @bitCast(@as(i32, @intFromFloat(@trunc(v)))));
        },
        0xA9 => blk: {
            const v: f32 = @bitCast(@as(u32, @truncate(raw)));
            if (std.math.isNan(v) or v >= 4294967296.0 or v <= -1.0) return fail(ctx, error.TrapUnreachable);
            break :blk @as(u32, @intFromFloat(@trunc(v)));
        },
        0xAA => blk: {
            const v: f64 = @bitCast(raw);
            if (std.math.isNan(v) or v >= 2147483648.0 or v <= -2147483649.0) return fail(ctx, error.TrapUnreachable);
            break :blk @as(u32, @bitCast(@as(i32, @intFromFloat(@trunc(v)))));
        },
        0xAB => blk: {
            const v: f64 = @bitCast(raw);
            if (std.math.isNan(v) or v >= 4294967296.0 or v <= -1.0) return fail(ctx, error.TrapUnreachable);
            break :blk @as(u32, @intFromFloat(@trunc(v)));
        },
        0xAC => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw)))))),
        0xAE => blk: {
            const v: f32 = @bitCast(@as(u32, @truncate(raw)));
            if (std.math.isNan(v) or v >= 9223372036854775808.0 or v < -9223372036854775808.0) return fail(ctx, error.TrapUnreachable);
            break :blk @bitCast(@as(i64, @intFromFloat(@trunc(v))));
        },
        0xAF => blk: {
            const v: f32 = @bitCast(@as(u32, @truncate(raw)));
            if (std.math.isNan(v) or v >= 18446744073709551616.0 or v <= -1.0) return fail(ctx, error.TrapUnreachable);
            break :blk @as(u64, @intFromFloat(@trunc(v)));
        },
        0xB0 => blk: {
            const v: f64 = @bitCast(raw);
            if (std.math.isNan(v) or v >= 9223372036854775808.0 or v < -9223372036854775808.0) return fail(ctx, error.TrapUnreachable);
            break :blk @bitCast(@as(i64, @intFromFloat(@trunc(v))));
        },
        0xB1 => blk: {
            const v: f64 = @bitCast(raw);
            if (std.math.isNan(v) or v >= 18446744073709551616.0 or v <= -1.0) return fail(ctx, error.TrapUnreachable);
            break :blk @as(u64, @intFromFloat(@trunc(v)));
        },
        0xB2 => @as(u32, @bitCast(@as(f32, @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw)))))))),
        0xB3 => @as(u32, @bitCast(@as(f32, @floatFromInt(@as(u32, @truncate(raw)))))),
        0xB4 => @as(u32, @bitCast(@as(f32, @floatFromInt(@as(i64, @bitCast(raw)))))),
        0xB5 => @as(u32, @bitCast(@as(f32, @floatFromInt(raw)))),
        0xB6 => @as(u32, @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(raw)))))),
        0xB7 => @bitCast(@as(f64, @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw))))))),
        0xB8 => @bitCast(@as(f64, @floatFromInt(@as(u32, @truncate(raw))))),
        0xB9 => @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(raw))))),
        0xBA => @bitCast(@as(f64, @floatFromInt(raw))),
        0xBB => @bitCast(@as(f64, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))))),
        0xBD, 0xBF => raw,
        0xC0 => @as(u32, @bitCast(@as(i32, @as(i8, @truncate(@as(i32, @bitCast(@as(u32, @truncate(raw))))))))),
        0xC1 => @as(u32, @bitCast(@as(i32, @as(i16, @truncate(@as(i32, @bitCast(@as(u32, @truncate(raw))))))))),
        0xC2 => @bitCast(@as(i64, @as(i8, @truncate(@as(i64, @bitCast(raw)))))),
        0xC3 => @bitCast(@as(i64, @as(i16, @truncate(@as(i64, @bitCast(raw)))))),
        0xC4 => @bitCast(@as(i64, @as(i32, @truncate(@as(i64, @bitCast(raw)))))),
        else => raw,
    };
    dispatchNext(ctx, pc + 1, sp);
}

fn opExtFC(ctx: *ExecCtx, pc: usize, sp_in: usize) void {
    const dop = ctx.ops[pc];
    var sp = sp_in;
    if (dop.sub <= 7) {
        const raw = ctx.rt.eval_stack[sp - 1];
        ctx.rt.eval_stack[sp - 1] = switch (dop.sub) {
            0 => blk: {
                const v: f32 = @bitCast(@as(u32, @truncate(raw)));
                const out: i32 = if (std.math.isNan(v)) 0 else if (v >= 2147483648.0) std.math.maxInt(i32) else if (v <= -2147483648.0) std.math.minInt(i32) else @intFromFloat(@trunc(v));
                break :blk @as(u32, @bitCast(out));
            },
            1 => blk: {
                const v: f32 = @bitCast(@as(u32, @truncate(raw)));
                break :blk if (std.math.isNan(v) or v <= -1.0) 0 else if (v >= 4294967296.0) std.math.maxInt(u32) else @as(u32, @intFromFloat(@trunc(@max(0.0, v))));
            },
            2 => blk: {
                const v: f64 = @bitCast(raw);
                const out: i32 = if (std.math.isNan(v)) 0 else if (v >= 2147483648.0) std.math.maxInt(i32) else if (v <= -2147483649.0) std.math.minInt(i32) else @intFromFloat(@trunc(v));
                break :blk @as(u32, @bitCast(out));
            },
            3 => blk: {
                const v: f64 = @bitCast(raw);
                break :blk if (std.math.isNan(v) or v <= -1.0) 0 else if (v >= 4294967296.0) std.math.maxInt(u32) else @as(u32, @intFromFloat(@trunc(@max(0.0, v))));
            },
            4 => blk: {
                const v: f32 = @bitCast(@as(u32, @truncate(raw)));
                const out: i64 = if (std.math.isNan(v)) 0 else if (v >= 9223372036854775808.0) std.math.maxInt(i64) else if (v <= -9223372036854775808.0) std.math.minInt(i64) else @intFromFloat(@trunc(v));
                break :blk @bitCast(out);
            },
            5 => blk: {
                const v: f32 = @bitCast(@as(u32, @truncate(raw)));
                break :blk if (std.math.isNan(v) or v <= -1.0) 0 else if (v >= 18446744073709551616.0) std.math.maxInt(u64) else @as(u64, @intFromFloat(@trunc(@max(0.0, v))));
            },
            6 => blk: {
                const v: f64 = @bitCast(raw);
                const out: i64 = if (std.math.isNan(v)) 0 else if (v >= 9223372036854775808.0) std.math.maxInt(i64) else if (v <= -9223372036854775808.0) std.math.minInt(i64) else @intFromFloat(@trunc(v));
                break :blk @bitCast(out);
            },
            7 => blk: {
                const v: f64 = @bitCast(raw);
                break :blk if (std.math.isNan(v) or v <= -1.0) 0 else if (v >= 18446744073709551616.0) std.math.maxInt(u64) else @as(u64, @intFromFloat(@trunc(@max(0.0, v))));
            },
            else => unreachable,
        };
    } else if (dop.sub == 8) {
        // memory.init(dst, src_offset, len)
        sp -= 3;
        const dst: u32 = @truncate(ctx.rt.eval_stack[sp]);
        const soff: u32 = @truncate(ctx.rt.eval_stack[sp + 1]);
        const n: u32 = @truncate(ctx.rt.eval_stack[sp + 2]);
        if (dop.aux >= ctx.rt.data_segments.len) return fail(ctx, error.OutOfMemoryBounds);
        const seg = ctx.rt.data_segments[dop.aux];
        if (@as(u64, soff) + @as(u64, n) > seg.len) return fail(ctx, error.OutOfMemoryBounds);
        const doff = ctx.rt.checkMem(dst, n) catch |err| return fail(ctx, err);
        if (n > 0) @memcpy(ctx.rt.mem.items[doff .. doff + n], seg[soff .. soff + n]);
    } else if (dop.sub == 9 or dop.sub == 13) {
        // data.drop / elem.drop — no-op on persistent VM
    } else if (dop.sub == 10) {
        sp -= 3;
        const dst: u32 = @truncate(ctx.rt.eval_stack[sp]);
        const src: u32 = @truncate(ctx.rt.eval_stack[sp + 1]);
        const n: u32 = @truncate(ctx.rt.eval_stack[sp + 2]);
        const doff = ctx.rt.checkMem(dst, n) catch |err| return fail(ctx, err);
        const soff = ctx.rt.checkMem(src, n) catch |err| return fail(ctx, err);
        if (n > 0) {
            if (doff < soff) {
                std.mem.copyForwards(u8, ctx.rt.mem.items[doff .. doff + n], ctx.rt.mem.items[soff .. soff + n]);
            } else {
                std.mem.copyBackwards(u8, ctx.rt.mem.items[doff .. doff + n], ctx.rt.mem.items[soff .. soff + n]);
            }
        }
    } else if (dop.sub == 11) {
        sp -= 3;
        const dst: u32 = @truncate(ctx.rt.eval_stack[sp]);
        const val: u8 = @truncate(ctx.rt.eval_stack[sp + 1]);
        const n: u32 = @truncate(ctx.rt.eval_stack[sp + 2]);
        const doff = ctx.rt.checkMem(dst, n) catch |err| return fail(ctx, err);
        if (n > 0) @memset(ctx.rt.mem.items[doff .. doff + n], val);
    } else {
        return fail(ctx, error.UnsupportedFeature);
    }
    dispatchNext(ctx, pc + 1, sp);
}

const op_table: [256]OpHandler = blk: {
    var t: [256]OpHandler = @splat(&opUnsupported);
    t[0x00] = &opUnreachable;
    t[0x01] = &opNop;
    t[0x02] = &opBlock;
    t[0x03] = &opLoop;
    t[0x04] = &opIf;
    t[0x05] = &opElse;
    t[0x0B] = &opEnd;
    t[0x0C] = &opBranch;
    t[0x0D] = &opBranch;
    t[0x0E] = &opBranch;
    t[0x0F] = &opReturn;
    t[0x10] = &opCall;
    t[0x11] = &opCall;
    t[0x1A] = &opDrop;
    t[0x1B] = &opSelect;
    t[0x1C] = &opSelect;
    t[0x20] = &opLocalGet;
    t[0x21] = &opLocalSet;
    t[0x22] = &opLocalTee;
    t[0x23] = &opGlobalGet;
    t[0x24] = &opGlobalSet;
    for (0x28..0x36) |i| t[i] = &opMemLoad;
    for (0x36..0x3F) |i| t[i] = &opMemStore;
    t[0x3F] = &opMemSize;
    t[0x40] = &opMemGrow;
    t[0x41] = &opConst;
    t[0x42] = &opConst;
    t[0x43] = &opConst;
    t[0x44] = &opConst;
    t[0x45] = &opI32Eqz;
    for (0x46..0x50) |i| t[i] = &opI32Cmp;
    t[0x50] = &opI64Eqz;
    for (0x51..0x5B) |i| t[i] = &opI64Cmp;
    for (0x5B..0x61) |i| t[i] = &opF32Cmp;
    for (0x61..0x67) |i| t[i] = &opF64Cmp;
    for (0x67..0x6A) |i| t[i] = &opI32Un;
    for (0x6A..0x79) |i| t[i] = &opI32Bin;
    for (0x79..0x7C) |i| t[i] = &opI64Un;
    for (0x7C..0x8B) |i| t[i] = &opI64Bin;
    for (0x8B..0x92) |i| t[i] = &opF32Un;
    for (0x92..0x99) |i| t[i] = &opF32Bin;
    for (0x99..0xA0) |i| t[i] = &opF64Un;
    for (0xA0..0xA7) |i| t[i] = &opF64Bin;
    for (0xA7..0xC5) |i| t[i] = &opConvert;
    t[0xFC] = &opExtFC;
    break :blk t;
};

fn callFunction(
    rt: *WasmInstance,
    func_idx: u32,
    call_args: []const Value,
    frame_base: usize,
    ctrl_base: usize,
) WasmError!?Value {
    if (rt.exited) return null;
    if (rt.call_depth >= rt.limits.max_call_depth) return error.StackOverflow;
    rt.call_depth += 1;
    defer rt.call_depth -= 1;

    if (func_idx < rt.imports.len) {
        const imp = rt.imports[func_idx];
        if (rt.import_fn) |handler| {
            return handler(rt.host_ctx, rt, imp.module, imp.name, call_args);
        }
        return error.UnknownImport;
    }
    const def_idx = func_idx - @as(u32, @intCast(rt.imports.len));
    if (def_idx >= rt.funcs.len) return error.InvalidType;
    const f = &rt.funcs[def_idx];
    const sig = rt.types[f.type_idx];

    const total_locals: usize = sig.param_len + f.local_count;
    const stack_base = frame_base + total_locals;
    if (stack_base + f.max_stack > rt.limits.max_eval_stack) return error.StackOverflow;
    if (ctrl_base + 1 >= rt.limits.max_ctrl_stack) return error.StackOverflow;

    for (0..sig.param_len) |i| {
        rt.eval_stack[frame_base + i] = if (i < call_args.len) call_args[i].encode() else 0;
    }
    if (f.local_count > 0) {
        @memset(rt.eval_stack[frame_base + sig.param_len .. stack_base], 0);
    }

    rt.ctrl_stack[ctrl_base] = .{
        .kind = .block,
        .start_pc = 0,
        .else_pc = 0,
        .end_pc = @intCast(f.ops.len -| 1),
        .stack_height = stack_base,
        .arity = sig.result_len,
        .param_arity = 0,
    };

    var ctx = ExecCtx{
        .rt = rt,
        .f = f,
        .sig = sig,
        .ops = f.ops,
        .locals = rt.eval_stack[frame_base..stack_base],
        .stack_base = stack_base,
        .ctrl_base = ctrl_base,
        .cp = ctrl_base + 1,
    };

    if (ctx.ops.len == 0) return null;
    if (comptime is_wasm_host) {
        var cur_pc: usize = 0;
        var cur_sp: usize = stack_base;
        while (cur_pc < ctx.ops.len and !ctx.rt.exited) {
            ctx.running = false;
            op_table[ctx.ops[cur_pc].op](&ctx, cur_pc, cur_sp);
            if (!ctx.running or ctx.err != null) break;
            cur_pc = ctx.next_pc;
            cur_sp = ctx.next_sp;
        }
    } else {
        op_table[ctx.ops[0].op](&ctx, 0, stack_base);
    }
    if (ctx.err) |e| return e;
    return ctx.result;
}

// ============================================================================
// Unit Tests
// ============================================================================

fn testHostImport(
    host_ctx: ?*anyopaque,
    rt: *WasmInstance,
    _: []const u8,
    name: []const u8,
    args: []const Value,
) WasmError!?Value {
    _ = host_ctx;
    _ = rt;
    if (std.mem.eql(u8, name, "add1")) {
        return .{ .i32 = (try args[0].asI32()) + 1 };
    }
    return null;
}

test "WasmInstance arithmetic, bulk memory, recursion, and host imports" {
    // Module:
    //   import "env"."add1": (i32) -> i32 (func 0)
    //   func 1: (i32) -> i32: mem.fill + mem.copy + add1
    //   func 2: recursive sum_down(n: i32) -> i32 (tests heap ctrl_stack)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        // Type section (sec 1): (i32)->i32
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        // Import section (sec 2): env.add1 -> type 0
        0x02, 0x0C, 0x01, 0x03, 'e',  'n',  'v',  0x04,
        'a',  'd',  'd',  '1',  0x00, 0x00,
        // Function section (sec 3): 2 defined funcs (type 0, type 0)
        0x03, 0x03,
        0x02, 0x00, 0x00,
        // Memory section (sec 5): 1 page
        0x05, 0x03, 0x01, 0x00, 0x01,
        // Global section (sec 6): 1 i32 global = 10
        0x06, 0x06, 0x01, 0x7F, 0x00, 0x41, 10,   0x0B,
        // Export section (sec 7): f, sum, g
        0x07, 0x0F, 0x03, 0x01, 'f',  0x00, 0x01, 0x03,
        's',  'u',  'm',  0x00, 0x02, 0x01, 'g',  0x03,
        0x00,
        // Code section (sec 10)
        0x0A, 0x39, 0x02,
        // body func 1: memory.fill(0, 0x2A, 4); memory.copy(16, 0, 4); return add1(i32.load8_u(18) + p0)
        0x1F, 0x00, 0x41, 0x00,
        0x41, 0x2A, 0x41, 0x04, 0xFC, 0x0B, 0x00, 0x41,
        0x10, 0x41, 0x00, 0x41, 0x04, 0xFC, 0x0A, 0x00,
        0x00, 0x41, 0x12, 0x2D, 0x00, 0x00, 0x20, 0x00,
        0x6A, 0x10, 0x00, 0x0B,
        // body func 2: if (p0 <= 0) 0 else p0 + sum(p0 - 1)
        0x17, 0x00, 0x20, 0x00,
        0x41, 0x00, 0x4C, 0x04, 0x7F, 0x41, 0x00, 0x05,
        0x20, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6B, 0x10,
        0x02, 0x6A, 0x0B, 0x0B,
    };

    var inst = try WasmInstance.init(std.testing.allocator, &wasm, null, testHostImport);
    defer inst.deinit();

    try std.testing.expectEqual(@as(?u64, 10), inst.findExportGlobal("g"));

    const r1 = (try inst.callExport("f", &.{.{ .i32 = 8 }})).?;
    try std.testing.expectEqual(@as(i32, 0x2A + 8 + 1), try r1.asI32());

    // Deep recursion 100 levels (would stress large C stack frames without heap ctrl_stack)
    const r2 = (try inst.callExport("sum", &.{.{ .i32 = 100 }})).?;
    try std.testing.expectEqual(@as(i32, 5050), try r2.asI32());
}

test "WasmInstance handles >65535 op if/else targets without u16 truncation" {
    var body = std.ArrayListUnmanaged(u8).empty;
    defer body.deinit(std.testing.allocator);
    // local.get 0; if (result i32) { 70000 nops; i32.const 11 } else { i32.const 99 } end end
    try body.appendSlice(std.testing.allocator, &.{ 0x20, 0x00, 0x04, 0x7F });
    try body.appendNTimes(std.testing.allocator, 0x01, 70000);
    try body.appendSlice(std.testing.allocator, &.{ 0x41, 11, 0x05, 0x41, 99, 0x0B, 0x0B });

    const decoded = try decodeFunctionBody(std.testing.allocator, body.items);
    defer std.testing.allocator.free(decoded.ops);
    defer std.testing.allocator.free(decoded.br_targets);

    // Find the `if` op at index 1 and check else_pc > 65535 and end_pc > 70000
    try std.testing.expect(decoded.ops[1].op == 0x04);
    try std.testing.expect(decoded.ops[1].aux > 65535);
    try std.testing.expect(decoded.ops[1].imm32() > 70000);
}
