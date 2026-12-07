//! Zero-allocation freestanding subset of `zhigh.collections`:
//! `Sequence`, `seq`, `combinators`, `fn_traits`, and `traits`.

pub const traits = @import("traits.zig");
pub const fn_traits = @import("fn_traits.zig");
pub const combinators = @import("combinators.zig");
pub const seq = @import("seq.zig");

pub const Sequence = seq.Sequence;
