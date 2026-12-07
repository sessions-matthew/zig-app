//! Extended-Compiler Inline-Closure HTTP + JSON + `?.` Service (`./compiler/out/bin/zig build run-ext-web`):
//! Demonstrates `zhigh.http.Router`, `zhigh.http.Server`, `zhigh.http.get`/`postJson`,
//! `zhigh.box` shared GC state, inferred block/error-set lambdas (`req => { ... }`), and `?.`.

const std = @import("std");
const zhigh = @import("zhigh");

const Discount = struct {
    code: []const u8,
    pct: ?u32 = null,
};

const Address = struct {
    city: []const u8,
    zip: ?[]const u8 = null,
};

const Customer = struct {
    name: zhigh.String,
    address: ?Address = null,
    discount: ?Discount = null,
};

const OrderReq = struct {
    sku: zhigh.String,
    cents: u64,
    customer: ?Customer = null,
};

const OrderReply = struct {
    region: zhigh.String,
    sku: zhigh.String,
    final_cents: u64,
    zip: zhigh.String,
};

const HealthReply = struct {
    service: zhigh.String,
    hits: usize,
    revenue_cents: u64,
};

pub fn main() !void {
    std.debug.assert(zhigh.has_compiler_extensions);

    const service_name: []const u8 = "checkout-ext";
    var hits = std.atomic.Value(usize).init(0);
    const revenue_cents = zhigh.box(@as(u64, 0));

    var router = zhigh.Router.init();

    // Short arrow route handler capturing `service_name`, `hits`, and GC-boxed `revenue_cents`
    router.get("/health", req => req.jsonResp(.ok, .{
        .service = service_name,
        .hits = hits.fetchAdd(1, .monotonic) + 1,
        .revenue_cents = revenue_cents.*,
    }));

    // Inferred-return & inferred-error-set block closure (`req => { ... }`) with zero type annotations!
    router.post("/orders/:region", req => {
        const order = try req.json(OrderReq);
        const region = req.param("region") orelse "global";
        const pct: u64 = order.customer?.discount?.pct orelse 0;
        const zip = order.customer?.address?.zip orelse "00000";
        const final_cents = order.cents - (order.cents * pct) / 100;

        revenue_cents.* += final_cents;
        _ = hits.fetchAdd(1, .monotonic);

        return req.jsonResp(.created, .{
            .region = region,
            .sku = order.sku,
            .final_cents = final_cents,
            .zip = zip,
        });
    });

    var srv = try zhigh.http.Server.listen("127.0.0.1", 0, &router);
    defer srv.deinit();

    var wg: zhigh.WaitGroup = .{};
    wg.spawn(() => {
        srv.serve(3) catch {};
    });

    const base_url = zhigh.fmt("http://127.0.0.1:{d}", .{srv.port()});

    // Request 1: Nested customer with 20% discount and shipping zip
    const url1 = zhigh.fmt("{s}/orders/us-west", .{base_url.bytes()});
    const r1 = try zhigh.http.postJson(url1.bytes(), OrderReq{
        .sku = "keyboard-pro",
        .cents = 15000,
        .customer = .{
            .name = "Ada",
            .address = .{ .city = "San Francisco", .zip = "94107" },
            .discount = .{ .code = "ZHIGH20", .pct = 20 },
        },
    });
    const body1 = try r1.json(OrderReply);
    std.debug.assert(r1.statusCode() == 201);
    std.debug.assert(body1.final_cents == 12000);
    std.debug.assert(body1.sku == "keyboard-pro");
    std.debug.assert(body1.zip == "94107");
    zhigh.println(.{ "[http/order-1]", body1.region, body1.sku, "cents:", body1.final_cents, "zip:", body1.zip });

    // Request 2: Sparse payload with `customer = null` falling back cleanly via `?. ... orelse`
    const url2 = zhigh.fmt("{s}/orders/eu-central", .{base_url.bytes()});
    const r2 = try zhigh.http.postJson(url2.bytes(), OrderReq{
        .sku = "usb-dock",
        .cents = 4500,
        .customer = null,
    });
    const body2 = try r2.json(OrderReply);
    std.debug.assert(r2.statusCode() == 201);
    std.debug.assert(body2.final_cents == 4500);
    std.debug.assert(body2.zip == "00000");
    zhigh.println(.{ "[http/order-2]", body2.region, body2.sku, "cents:", body2.final_cents, "zip:", body2.zip });

    // Request 3: Health summary verifying accumulated hits and revenue across closures
    const url3 = zhigh.fmt("{s}/health", .{base_url.bytes()});
    const r3 = try zhigh.http.get(url3.bytes());
    const health = try r3.json(HealthReply);
    wg.wait();

    std.debug.assert(r3.statusCode() == 200);
    std.debug.assert(health.service == "checkout-ext");
    std.debug.assert(health.hits == 3);
    std.debug.assert(health.revenue_cents == 16500);
    zhigh.println(.{ "[http/health]", health.service, "hits:", health.hits, "revenue_cents:", health.revenue_cents });
}
