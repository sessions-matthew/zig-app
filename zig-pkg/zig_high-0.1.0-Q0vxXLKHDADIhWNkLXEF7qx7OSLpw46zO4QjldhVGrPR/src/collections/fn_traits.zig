//! Re-exports `zhigh.func.traits` so collection pipelines (`List`, `Sequence`) stay unified.

const func_traits = @import("func").traits;

pub const RuntimeEnv = func_traits.RuntimeEnv;
pub const toRuntimeEnv = func_traits.toRuntimeEnv;
pub const PrependTuple = func_traits.PrependTuple;
pub const prependArg = func_traits.prependArg;
pub const StoredFn = func_traits.StoredFn;
pub const toStored = func_traits.toStored;
pub const call0 = func_traits.call0;
pub const call1 = func_traits.call1;
pub const call2 = func_traits.call2;
pub const ReturnType0 = func_traits.ReturnType0;
pub const ReturnType1 = func_traits.ReturnType1;
pub const ReturnType2 = func_traits.ReturnType2;
pub const FoldAccType = func_traits.FoldAccType;
