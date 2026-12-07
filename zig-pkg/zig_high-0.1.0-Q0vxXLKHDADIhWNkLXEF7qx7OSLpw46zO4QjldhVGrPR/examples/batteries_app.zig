//! Everyday High-Level Batteries showcase (`zig build run-batteries`):
//! Combines `zhigh.cli`, `zhigh.time`, `zhigh.fs`/`path`/`proc`, `zhigh.json` (`zhigh.j`, `.query`,
//! `.setPath`, JSONC comments + `camelCase` binding, `writePrettyFile`), `zhigh.errors`, and a live loopback `zhigh.http` Server + Client round-trip.

const std = @import("std");
const zhigh = @import("zhigh");

const ServiceConfig = struct {
    service_name: zhigh.String = zhigh.String.fromLiteral("telemetry-api"),
    port: u16 = 0,
    verbose: bool = false,

    pub const shorts = .{
        .port = 'p',
        .verbose = 'v',
    };
};

const EventRow = struct {
    kind: zhigh.Symbol,
    source: zhigh.String,
    ts: zhigh.DateTime,
    latency_ms: i64,
};

pub fn main() !void {
    const sw = zhigh.Stopwatch.start();

    // 1. Comptime CLI parsing + ISO-8601 DateTime (printed cleanly via DateTime.format)
    const cli_cfg = try zhigh.cli.parseSlice(ServiceConfig, &.{ "--service-name=edge-gw", "-v" });
    const started_at = zhigh.DateTime.nowUtc();
    zhigh.println(.{ "[cli+time] service:", cli_cfg.service_name, "| utc:", started_at });

    // 2. First-class 16B GC closures (`zhigh.closure`), unpacked `zhigh.bind`, & fluent `op` chains
    const next_id = zhigh.closure(.{10}, struct {
        pub fn _(n: *i64) i64 {
            n.* += 1;
            return n.*;
        }
    });
    const threshold: i64 = 5;
    const vals = zhigh.listOf(.{ 2, 6, 9, 12 });
    const boosted = vals.seq()
        .filter(zhigh.bind(.{threshold}, struct {
            pub fn _(min: i64, x: i64) bool {
                return x >= min;
            }
        }))
        .map(zhigh.op.mul(2).then(zhigh.op.add(1)))
        .sum();
    zhigh.println(.{ "[func] counter:", next_id.call(), next_id.call(), "| boosted:", boosted });

    // 3. Dynamic JS-style JSON builder (`zhigh.j`), dot-path queries, & in-place mutation
    var doc = zhigh.j(.{
        .service = cli_cfg.service_name,
        .limits = .{ .rps = 500, .burst = null },
        .tags = .{ "zig", "dod" },
    });
    doc.setPath("limits.burst", 1000);
    zhigh.println(.{ "[json/dyn] burst:", doc.query("limits.burst").intOr(0), "| missing:", doc.field("none").strOr("n/a"), "| doc:", doc });

    // 3. Parse lenient JSONC (with comments & trailing commas) into camelCase/snake_case struct
    const Settings = struct { max_retries: u8, bind_host: zhigh.String };
    const cfg_parsed = try zhigh.parseJson(Settings,
        \\{
        \\  // JSONC comments and trailing commas supported natively
        \\  "maxRetries": 3,
        \\  "bindHost": "127.0.0.1",
        \\}
    );
    zhigh.println(.{ "[json/jsonc] retries:", cfg_parsed.max_retries, "| host:", cfg_parsed.bind_host });

    // 4. Write & read JSON Table via `zhigh.json.writePrettyFile` / `readFile` + `zhigh.fs`
    var events: zhigh.Table(EventRow) = .{};
    _ = events.insert(.{ .kind = zhigh.sym("evt.boot"), .source = zhigh.str("gw-01"), .ts = started_at, .latency_ms = 12 });
    _ = events.insert(.{ .kind = zhigh.sym("evt.sync"), .source = zhigh.str("gw-01"), .ts = started_at.add(zhigh.Duration.fromMilliseconds(250)), .latency_ms = 38 });

    const tmp_path = zhigh.path.join(&.{ ".zig-cache", "batteries_events.json" });
    defer zhigh.fs.removeFile(tmp_path.bytes()) catch {};

    try zhigh.json.writePrettyFile(tmp_path.bytes(), events);
    const reloaded = try zhigh.json.readFile(zhigh.Table(EventRow), tmp_path.bytes());
    const saved_text = try zhigh.fs.readText(tmp_path.bytes());
    zhigh.println(.{ "[fs+json] persisted rows:", reloaded.len(), "| lines:", zhigh.fs.lines(saved_text.bytes()).seq().count() });

    // 5. Rich thread-local Error context
    const missing = zhigh.fs.readText(".zig-cache/nonexistent_config.json");
    if (missing) |_| {} else |err| {
        zhigh.println(.{ "[errors] caught", @errorName(err), "-> context:", zhigh.lastError().? });
        zhigh.clearError();
    }

    // 6. Subprocess capture (`zhigh.proc`)
    if (comptime std.process.can_spawn) {
        const echo_res = try zhigh.proc.run(&.{ "/bin/echo", "zhigh-proc-ready" });
        zhigh.println(.{ "[proc] exit:", echo_res.exitCode().?, "| out:", echo_res.stdout.trim() });
    }

    // 7. Data-oriented HTTP Router + concurrent Server + HTTP Client JSON round-trip
    var router = zhigh.Router.init();
    const handlers = struct {
        fn ingest(req: *zhigh.HttpRequest) !zhigh.HttpResponse {
            const Body = struct { node: zhigh.String, ok: bool };
            const body = try req.json(Body);
            const node_id = req.param("node") orelse "unknown";
            return req.jsonResp(.created, .{ .accepted = body.ok, .node = node_id, .source = body.node });
        }
    };
    router.post("/ingest/:node", handlers.ingest);

    var srv = try zhigh.http.Server.listen(cfg_parsed.bind_host.bytes(), cli_cfg.port, &router);
    defer srv.deinit();

    var wg: zhigh.WaitGroup = .{};
    wg.goFn(zhigh.bind(.{ .srv = &srv }, struct {
        fn run(c: anytype) void {
            c.srv.serve(1) catch {};
        }
    }.run));

    const url = zhigh.fmt("http://127.0.0.1:{d}/ingest/alpha-7", .{srv.port()});
    const reply = try zhigh.http.postJson(url.bytes(), .{ .node = cli_cfg.service_name, .ok = true });
    wg.wait();

    zhigh.println(.{ "[http] status:", reply.statusCode(), "| body:", reply.body, "| elapsed:", sw.elapsed() });
}
