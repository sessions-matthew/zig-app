//! Extended-Compiler Data-Oriented Pipeline (`./compiler/out/bin/zig build run-ext-pipeline`):
//! Combines `zhigh.Table` (SoA), `zhigh.Symbol`, `zhigh.mustRe` (Regex), `zhigh.List` /
//! `zhigh.Sequence`, `events.groupBy(...)` / `events.associateBy(...)`, short arrow
//! lambdas with inferred `fold` seed types, and `?.` optional chaining.

const std = @import("std");
const zhigh = @import("zhigh");

const MetricRow = struct {
    service: zhigh.Symbol,
    latency_ms: u32,
    ok: bool,
};

const OwnerInfo = struct {
    team: []const u8,
    pager: ?[]const u8 = null,
};

const NodeMeta = struct {
    region: []const u8,
    owner: ?OwnerInfo = null,
};

const TraceEvent = struct {
    trace_id: []const u8,
    service: zhigh.Symbol,
    latency_ms: u32,
    ok: bool,
    meta: ?NodeMeta = null,
};

const ServiceSummary = struct {
    service: zhigh.Symbol,
    count: usize,
    total_ms: u32,
};

pub fn main() !void {
    std.debug.assert(zhigh.has_compiler_extensions);
    try runPipeline(50);
}

fn runPipeline(sla_ms: u32) !void {
    const log_lines = [_][]const u8{
        "svc=auth trace=tr-01 ms=18 ok=true region=us-west team=sec-core pager=pg-sec",
        "svc=billing trace=tr-02 ms=84 ok=true region=us-east team=payments",
        "svc=auth trace=tr-03 ms=62 ok=false region=eu-west",
        "svc=search trace=tr-04 ms=14 ok=true",
        "svc=billing trace=tr-05 ms=110 ok=false region=us-west team=payments",
    };

    const pat = zhigh.mustRe(
        "^svc=([a-z-]+) trace=([a-z0-9-]+) ms=(\\d+) ok=(true|false)(?: region=([a-z0-9-]+))?(?: team=([a-z-]+))?(?: pager=([a-z-]+))?$",
    );

    var table: zhigh.Table(MetricRow) = .{};
    var events = zhigh.List(TraceEvent).init();

    for (log_lines) |line| {
        const m = pat.find(line).?;
        const svc = zhigh.sym(m.group(1).?);
        const trace_id = m.group(2).?;
        const latency_ms = try std.fmt.parseInt(u32, m.group(3).?, 10);
        const ok = m.group(4) == "true";

        const owner: ?OwnerInfo = if (m.group(6)) |team| .{
            .team = team,
            .pager = m.group(7),
        } else null;
        const meta: ?NodeMeta = if (m.group(5)) |region| .{
            .region = region,
            .owner = owner,
        } else null;

        _ = table.insert(.{ .service = svc, .latency_ms = latency_ms, .ok = ok });
        events.append(.{
            .trace_id = trace_id,
            .service = svc,
            .latency_ms = latency_ms,
            .ok = ok,
            .meta = meta,
        });
    }

    // 1. DOD SoA column sweep + short lambda predicate on `Table`
    const dod_breaches = table.countWhere(row => !row.ok or row.latency_ms >= sla_ms);
    var total_latency: u32 = 0;
    for (table.constColumn(.latency_ms)) |ms| total_latency += ms;
    std.debug.assert(dod_breaches == 3 and total_latency == 288);
    zhigh.println(.{ "[dod+re] rows:", table.len(), "| total_ms:", total_latency, "| breaches:", dod_breaches });

    // 2. Sequence filter/map + optional-aware predicate without struct wrappers
    const breach_ms = events
        .seq()
        .filter(e => !e.ok or e.latency_ms >= sla_ms)
        .map(e => e.latency_ms)
        .sum();
    const region_breaches = events.count(e => (e.meta?.region != null) and e.latency_ms >= sla_ms);
    std.debug.assert(breach_ms == 256 and region_breaches == 3);
    zhigh.println(.{ "[seq] breach_ms:", breach_ms, "| region_breaches:", region_breaches });

    // 3. `events.groupBy(e => e.service)` + inferred-seed `fold(0, ...)` + `sortWith`
    var by_svc = events.groupBy(e => e.service);
    var summaries = zhigh.List(ServiceSummary).init();
    for (by_svc.keys(), by_svc.constValues()) |svc_sym, bucket| {
        const svc_total = bucket.fold(0, (acc, e) => acc + e.latency_ms);
        summaries.append(.{
            .service = svc_sym,
            .count = bucket.len(),
            .total_ms = svc_total,
        });
    }
    summaries.sortWith((a, b) => a.total_ms > b.total_ms);

    const top = summaries.get(0).?;
    std.debug.assert(summaries.len() == 3);
    std.debug.assert(top.service == .billing and top.service == "billing" and top.total_ms == 194);
    zhigh.println(.{ "[group] top_svc:", top.service, "| count:", top.count, "| total_ms:", top.total_ms });

    // 4. `events.associateBy(e => e.trace_id)` + multi-hop `?.` optional chaining
    var by_trace = events.associateBy(e => e.trace_id);
    const pager_01 = by_trace.get("tr-01")?.meta?.owner?.pager orelse "none";
    const team_02 = by_trace.get("tr-02")?.meta?.owner?.team orelse "unassigned";
    const pager_02 = by_trace.get("tr-02")?.meta?.owner?.pager orelse "none";
    const team_03 = by_trace.get("tr-03")?.meta?.owner?.team orelse "unassigned";
    const team_04 = by_trace.get("tr-04")?.meta?.owner?.team orelse "unassigned";
    const team_99 = by_trace.get("tr-99")?.meta?.owner?.team orelse "unassigned";

    std.debug.assert(pager_01 == "pg-sec");
    std.debug.assert(team_02 == "payments");
    std.debug.assert(pager_02 == "none");
    std.debug.assert(team_03 == "unassigned");
    std.debug.assert(team_04 == "unassigned");
    std.debug.assert(team_99 == "unassigned");

    zhigh.printfln("[opt-chain] tr-01.pager={s} tr-02.team={s} tr-03.team={s} tr-99.team={s}", .{
        pager_01,
        team_02,
        team_03,
        team_99,
    });
}
