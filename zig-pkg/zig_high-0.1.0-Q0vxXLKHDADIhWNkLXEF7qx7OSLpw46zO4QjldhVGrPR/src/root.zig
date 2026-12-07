//! `zig-high` (`zhigh`) — Modular High-Level & Data-Oriented Zig 0.17 Library.
//!
//! Combines Kotlin + Go ergonomics with Data-Oriented Design and pluggable
//! memory/Unicode/regex backends (Boehm GC, mimalloc, utf8proc, PCRE2, or pure-Zig).

pub const std = @import("std");
pub const zhigh = @This();
pub const zigh = @This();

pub const config = @import("config");
pub const runtime = @import("runtime");
pub const mem = @import("mem");
pub const gc = mem.gc;
pub const func = @import("func");
pub const op = func.op;

pub const str_mod = if (config.enable_strings) @import("str") else struct {};
pub const scan = if (config.enable_strings) str_mod.scan else struct {};
pub const ascii = if (config.enable_strings) str_mod.ascii else struct {};
pub const regex = if (config.enable_regex) @import("regex") else struct {};
pub const collections = if (config.enable_collections) @import("collections") else struct {};
pub const dod = if (config.enable_dod) @import("dod") else struct {};
pub const sync = if (config.enable_sync) @import("sync") else struct {};
pub const coro = if (config.enable_coro) @import("coro") else struct {};
pub const errors = if (config.enable_errors) @import("errors") else struct {};
pub const time = if (config.enable_time) @import("time") else struct {};
pub const json = if (config.enable_json) @import("json") else struct {};
pub const fs = if (config.enable_fs) @import("fs") else struct {};
pub const path = if (config.enable_fs) fs.path else struct {};
pub const proc = if (config.enable_fs) fs.proc else struct {};
pub const cli = if (config.enable_cli) @import("cli") else struct {};
pub const env = if (config.enable_cli) cli.env else struct {};
pub const http = if (config.enable_http) @import("http") else struct {};

pub const Arc = mem.Arc;
pub const WeakArc = mem.WeakArc;
pub const Rc = mem.Rc;
pub const ScopedArena = mem.ScopedArena;
pub const box = mem.box;
pub const __zhigh_gc_box = mem.__zhigh_gc_box;

pub const String = if (config.enable_strings) str_mod.String else void;
pub const StringBuilder = if (config.enable_strings) str_mod.StringBuilder else void;
pub const NormForm = if (config.enable_strings) str_mod.NormForm else void;
pub const Regex = if (config.enable_regex) regex.Regex else void;
pub const List = if (config.enable_collections) collections.List else void;
pub const Map = if (config.enable_collections) collections.Map else void;
pub const Set = if (config.enable_collections) collections.Set else void;
pub const Sequence = if (config.enable_collections) collections.Sequence else void;
pub const seq = if (config.enable_collections) collections.seq else struct {};
pub const groupBy = if (config.enable_collections) collections.groupBy else struct {};
pub const associateBy = if (config.enable_collections) collections.associateBy else struct {};
pub const Table = if (config.enable_dod) dod.Table else void;
pub const Pool = if (config.enable_dod) dod.Pool else void;
pub const Handle = if (config.enable_dod) dod.Handle else void;
pub const InternPool = if (config.enable_dod) dod.InternPool else void;
pub const Symbol = if (config.enable_dod) dod.Symbol else void;
pub const OrderedRing = if (config.enable_dod) dod.OrderedRing else void;
pub const Chan = if (config.enable_sync) sync.Chan else void;
pub const WaitGroup = if (config.enable_sync) sync.WaitGroup else void;
pub const ErrGroup = if (config.enable_sync) sync.ErrGroup else void;
pub const Select = if (config.enable_sync) sync.Select else void;
pub const Future = if (config.enable_sync) sync.Future else void;
pub const Promise = if (config.enable_sync) sync.Promise else void;
pub const sleepMs = if (config.enable_sync) sync.sleepMs else void;
pub const go = if (config.enable_sync) sync.go else void;
pub const goFn = if (config.enable_sync) sync.goFn else void;
pub const spawn = if (config.enable_sync) sync.spawn else void;
pub const waitAll = if (config.enable_sync) sync.waitAll else void;
pub const select = if (config.enable_sync) sync.select else void;
pub const all = if (config.enable_sync) sync.all else void;
pub const allFn = if (config.enable_sync) sync.allFn else void;
pub const future = if (config.enable_sync) sync.future else void;

// Closures, Inline Lambdas & Combinators
pub const Fn = func.Fn;
pub const Bound = func.Bound;
pub const Lam = func.Lam;
pub const lam = func.lam;
pub const bind = func.bind;
pub const fnOf = func.fnOf;
pub const fnOfAs = func.fnOfAs;
pub const borrowFn = func.borrowFn;
pub const borrowFnAs = func.borrowFnAs;
pub const closure = func.closure;
pub const closureAs = func.closureAs;
pub const toFn = func.toFn;
pub const toFnAs = func.toFnAs;
pub const has_compiler_extensions = config.has_compiler_extensions;

// Stackless Coroutines & Cooperative Scheduler
pub const CoroStatus = if (config.enable_coro) coro.CoroStatus else void;
pub const Poll = if (config.enable_coro) coro.Poll else void;
pub const TaskPoll = if (config.enable_coro) coro.TaskPoll else void;
pub const StepCtx = if (config.enable_coro) coro.StepCtx else void;
pub const Coro = if (config.enable_coro) coro.Coro else void;
pub const Generator = if (config.enable_coro) coro.Generator else void;
pub const Scheduler = if (config.enable_coro) coro.Scheduler else void;
pub const CoroCtx = if (config.enable_coro) coro.CoroCtx else void;
pub const TaskId = if (config.enable_coro) coro.TaskId else void;
pub const TaskHandle = if (config.enable_coro) coro.TaskHandle else void;
pub const Waker = if (config.enable_coro) coro.Waker else void;
pub const AsyncQueue = if (config.enable_coro) coro.AsyncQueue else void;
pub const Oneshot = if (config.enable_coro) coro.Oneshot else void;
pub const RecvPoll = if (config.enable_coro) coro.RecvPoll else void;
pub const makeCoro = if (config.enable_coro) coro.makeCoro else struct {};
pub const unfold = if (config.enable_coro) coro.unfold else struct {};
pub const gen = if (config.enable_coro) coro.gen else struct {};
pub const asyncQueue = prelude.asyncQueue;

// Errors, Time, JSON, Filesystem, CLI, and HTTP Batteries
pub const ErrorFrame = if (config.enable_errors) errors.ErrorFrame else void;
pub const fail = if (config.enable_errors) errors.fail else struct {};
pub const failAt = if (config.enable_errors) errors.failAt else struct {};
pub const wrap = if (config.enable_errors) errors.wrap else struct {};
pub const lastError = if (config.enable_errors) errors.lastError else struct {};
pub const clearError = if (config.enable_errors) errors.clearError else struct {};

pub const Duration = if (config.enable_time) time.Duration else void;
pub const Instant = if (config.enable_time) time.Instant else void;
pub const Stopwatch = if (config.enable_time) time.Stopwatch else void;
pub const DateTime = if (config.enable_time) time.DateTime else void;

pub const JsonValue = if (config.enable_json) json.JsonValue else void;
pub const j = if (config.enable_json) json.j else struct {};
pub const parseJson = if (config.enable_json) json.parse else struct {};
pub const toJson = if (config.enable_json) json.stringify else struct {};
pub const prettyJson = if (config.enable_json) json.pretty else struct {};
pub const CommandResult = if (config.enable_fs) fs.CommandResult else void;

pub const Router = if (config.enable_http) http.Router else void;
pub const HttpServer = if (config.enable_http) http.Server else void;
pub const HttpRequest = if (config.enable_http) http.Request else void;
pub const HttpResponse = if (config.enable_http) http.Response else void;

// Combinators (delegated to zhigh.op / zhigh.func.op)
pub const gt = op.gt;
pub const lt = op.lt;
pub const gte = op.gte;
pub const lte = op.lte;
pub const eq = op.eq;
pub const neq = op.neq;
pub const add = op.add;
pub const sub = op.sub;
pub const mul = op.mul;
pub const div = op.div;
pub const not = op.not;
pub const field = op.field;

// Prelude factories & pretty printing
pub const prelude = @import("prelude.zig");
pub const str = prelude.str;
pub const fmt = prelude.fmt;
pub const re = prelude.re;
pub const reWith = prelude.reWith;
pub const mustRe = prelude.mustRe;
pub const sym = prelude.sym;
pub const listOf = prelude.listOf;
pub const mapOf = prelude.mapOf;
pub const setOf = prelude.setOf;
pub const chan = prelude.chan;
pub const eql = prelude.eql;
pub const app = prelude.app;

pub const printer = @import("print.zig");
pub const print = printer.print;
pub const println = printer.println;
pub const printfln = printer.printfln;

test "zig-high cross-module integration smoke test" {
    if (comptime config.enable_strings and config.enable_collections and config.enable_dod) {
        var pool = if (config.is_ambient)
            InternPool.init()
        else
            InternPool.init(std.testing.allocator);
        defer pool.deinit();

        var greeting = if (config.is_ambient)
            try config.asErrorUnion(String.from("Hello, Data-Oriented Zig 0.17!"))
        else
            try config.asErrorUnion(String.from(std.testing.allocator, "Hello, Data-Oriented Zig 0.17!"));
        defer if (config.is_ambient) greeting.deinit() else greeting.deinit(std.testing.allocator);

        const s = try config.asErrorUnion(pool.internStr(greeting));
        try std.testing.expectEqualStrings("Hello, Data-Oriented Zig 0.17!", pool.resolve(s));

        if (comptime config.is_ambient) {
            var scores = try config.asErrorUnion(mapOf(.{ .alice = 10, .bob = 25 }));
            defer scores.deinit();
            try std.testing.expectEqual(@as(i64, 25), scores.get("bob").?);

            var nums = try config.asErrorUnion(listOf(.{ 1, 2, 3, 4 }));
            defer nums.deinit();
            try std.testing.expectEqual(@as(i64, 14), nums.seq().filter(gt(2)).map(mul(2)).sum());
        }
    }
}
