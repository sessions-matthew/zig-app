//! Standard Zig + zero-init Data-Oriented Design & high-level pipeline example (`zig build run-dod`).

const zhigh = @import("zhigh");

const EntityRow = struct {
    name: zhigh.Symbol,
    x: f32,
    y: f32,
    vx: f32,
    hp: i32,
};

pub fn main() void {
    // 1. Rich SSO + Unicode String (zero `try`, zero `runtime.init`)
    const clean = zhigh.str("  café e\u{0301}clair  ").trim().normalize(.nfc);
    const loud = clean.toUpper();
    zhigh.println(.{ "[str] normalized:", clean, "| upper:", loud, "| inline:", clean.isInline() });

    // 2. PCRE2 Regex with named capture groups
    const pat = zhigh.mustRe("(?<kind>[a-z]+):(?<hp>\\d+)");
    const m = pat.find("spawn boss:250 at sector-7").?;
    zhigh.println(.{ "[regex] matched:", m.slice(), "| kind:", m.named("kind").?, "| hp:", m.named("hp").? });

    // 3. Kotlin-style pipelines with combinators & aggregators
    const scores = zhigh.listOf(.{ -5, 10, 25, -2, 40 });
    const boosted_sum = scores.seq().filter(zhigh.gt(0)).map(zhigh.mul(2)).sum();
    zhigh.println(.{ "[seq] boosted positive score sum =", boosted_sum });

    const stats = zhigh.mapOf(.{ .hero = 100, .boss = 250 });
    zhigh.println(.{ "[map] stats =", stats });

    // 4. Data-Oriented Design: Global Symbol + SoA Table + Generational Pool
    var table: zhigh.Table(EntityRow) = .{};
    _ = table.insert(.{ .name = zhigh.sym("hero.knight"), .x = 0.0, .y = 0.0, .vx = 1.5, .hp = 100 });
    _ = table.insert(.{ .name = zhigh.sym("boss.dragon"), .x = 50.0, .y = 10.0, .vx = -0.5, .hp = 250 });

    // Cache-linear column sweep over X and VX
    for (table.column(.x), table.constColumn(.vx)) |*x, vx| {
        x.* += vx * 2.0;
    }

    var handles: zhigh.Pool(usize) = .{};
    const h0 = handles.insert(0);
    zhigh.println(.{ "[dod] entity:", table.get(0).name, "| moved x:", table.get(0).x, "| handle valid:", handles.isValid(h0) });
}
