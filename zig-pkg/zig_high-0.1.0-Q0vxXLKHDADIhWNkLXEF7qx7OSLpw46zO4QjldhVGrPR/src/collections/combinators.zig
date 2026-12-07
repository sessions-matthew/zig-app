//! Re-exports `zhigh.func.op` zero-allocation pipeline combinators.

const op = @import("func").op;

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
pub const and_ = op.and_;
pub const or_ = op.or_;
pub const pipe = op.pipe;
pub const field = op.field;
pub const fieldEq = op.fieldEq;
pub const fieldGt = op.fieldGt;
pub const fieldLt = op.fieldLt;
pub const startsWith = op.startsWith;
pub const endsWith = op.endsWith;
pub const containsStr = op.containsStr;
pub const nonEmpty = op.nonEmpty;
pub const asc = op.asc;
pub const desc = op.desc;
pub const ascBy = op.ascBy;
pub const descBy = op.descBy;
