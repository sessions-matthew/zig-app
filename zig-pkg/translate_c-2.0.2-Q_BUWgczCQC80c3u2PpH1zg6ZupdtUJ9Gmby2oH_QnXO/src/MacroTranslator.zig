const std = @import("std");
const math = std.math;
const mem = std.mem;
const assert = std.debug.assert;

const aro = @import("aro");
const CToken = aro.Tokenizer.Token;

const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const ZigNode = ast.Node;
const ZigTag = ZigNode.Tag;
const Scope = @import("Scope.zig");
const Translator = @import("Translator.zig");

const Error = Translator.Error;
pub const ParseError = Error || error{ParseError};

const MacroTranslator = @This();

t: *Translator,
macro: aro.Preprocessor.Macro,
name: []const u8,

tokens: []const CToken,
source: []const u8,
i: usize = 0,
/// If an object macro references a global var it needs to be converted into
/// an inline function.
refs_var_decl: bool = false,
/// When true, errors record `last_fail_msg` instead of emitting `@compileError`
/// so Pass 2 fallback preprocessing can retry cleanly.
suppress_fail_decl: bool = false,
last_fail_msg: ?[]const u8 = null,
/// Bitmask of parameters mutated directly in function-like macro bodies (promoted to pointers).
mut_param_mask: u64 = 0,
/// Current expression evaluation context (`false` at statement level / `(void)expr`).
value_used: bool = true,
/// Active `do { ... } while (0)` break target label and usage flag.
do_while_break_label: ?[]const u8 = null,
do_while_used_break: bool = false,

fn peek(mt: *const MacroTranslator) CToken.Id {
    if (mt.i >= mt.tokens.len) return .eof;
    return mt.tokens[mt.i].id;
}

fn eat(mt: *MacroTranslator, expected_id: CToken.Id) bool {
    if (mt.peek() == expected_id) {
        mt.i += 1;
        return true;
    }
    return false;
}

fn expect(mt: *MacroTranslator, expected_id: CToken.Id) ParseError!void {
    const next_id = mt.peek();
    if (next_id != expected_id and !(expected_id == .identifier and next_id == .extended_identifier)) {
        try mt.fail(
            "unable to translate C expr: expected '{s}' instead got '{s}'",
            .{ expected_id.symbol(), next_id.symbol() },
        );
        return error.ParseError;
    }
    mt.i += 1;
}

fn fail(mt: *MacroTranslator, comptime fmt: []const u8, args: anytype) !void {
    if (mt.suppress_fail_decl) {
        if (mt.last_fail_msg == null) {
            mt.last_fail_msg = try std.fmt.allocPrint(mt.t.arena, fmt, args);
        }
        return;
    }
    return mt.t.failDeclExtra(&mt.t.global_scope.base, mt.macro.loc, mt.name, fmt, args);
}

fn isConstKw(id: CToken.Id) bool {
    return switch (id) {
        .keyword_const, .keyword_const1, .keyword_const2 => true,
        else => false,
    };
}

fn isVolatileKw(id: CToken.Id) bool {
    return switch (id) {
        .keyword_volatile, .keyword_volatile1, .keyword_volatile2 => true,
        else => false,
    };
}

fn isRestrictKw(id: CToken.Id) bool {
    return switch (id) {
        .keyword_restrict, .keyword_restrict1, .keyword_restrict2 => true,
        else => false,
    };
}

fn isAsmKw(id: CToken.Id) bool {
    return switch (id) {
        .keyword_asm, .keyword_asm1, .keyword_asm2 => true,
        else => false,
    };
}

fn assignOpTag(id: CToken.Id) ?ZigTag {
    return switch (id) {
        .equal => .assign,
        .plus_equal => .add_assign,
        .minus_equal => .sub_assign,
        .asterisk_equal => .mul_assign,
        .slash_equal => .div_assign,
        .percent_equal => .mod_assign,
        .pipe_equal => .bit_or_assign,
        .ampersand_equal => .bit_and_assign,
        .caret_equal => .bit_xor_assign,
        .angle_bracket_angle_bracket_left_equal => .shl_assign,
        .angle_bracket_angle_bracket_right_equal => .shr_assign,
        else => null,
    };
}

fn isVoidMacroNode(node: ZigNode) bool {
    return switch (node.tag()) {
        .empty_block,
        .discard,
        .assign,
        .add_assign,
        .sub_assign,
        .mul_assign,
        .div_assign,
        .mod_assign,
        .bit_or_assign,
        .bit_and_assign,
        .bit_xor_assign,
        .shl_assign,
        .shr_assign,
        .asm_simple,
        .asm_full,
        .return_void,
        .@"return",
        .break_label,
        .continue_label,
        => true,
        .block => blk: {
            const stmts = node.castTag(.block).?.data.stmts;
            if (stmts.len == 0) break :blk true;
            break :blk stmts[stmts.len - 1].tag() != .break_val;
        },
        .block_single => isVoidMacroNode(node.castTag(.block_single).?.data),
        else => false,
    };
}

fn blockHasVarDecl(block_node: *ast.Payload.Block) bool {
    for (block_node.data.stmts) |s| {
        if (s.tag() == .var_decl or s.tag() == .var_simple) return true;
    }
    return false;
}

fn unwrapSingleMacroParam(tokens: []const CToken, start: usize, end: usize) ?u32 {
    var l = start;
    var r = end;
    while (l < r) {
        while (l + 1 < r and tokens[l].id == .l_paren and tokens[r - 1].id == .r_paren) {
            // Ensure outer parens match each other.
            var depth: usize = 0;
            var matched = true;
            for (l..r - 1) |k| {
                if (tokens[k].id == .l_paren) depth += 1 else if (tokens[k].id == .r_paren) {
                    depth -= 1;
                    if (depth == 0) {
                        matched = false;
                        break;
                    }
                }
            }
            if (!matched) break;
            l += 1;
            r -= 1;
        }
        if (r >= l + 2 and tokens[r - 2].id == .period and
            (tokens[r - 1].id == .identifier or tokens[r - 1].id == .extended_identifier))
        {
            r -= 2;
            continue;
        }
        break;
    }
    if (l + 1 == r and (tokens[l].id == .macro_param or tokens[l].id == .macro_param_no_expand)) {
        return tokens[l].end;
    }
    return null;
}

fn computeMutatedParamMask(mt: *const MacroTranslator) u64 {
    if (mt.macro.params.len == 0 or mt.macro.params.len > 64) return 0;
    var mask: u64 = 0;
    const toks = mt.tokens;

    for (toks, 0..) |tok, idx| {
        if (tok.id == .macro_param or tok.id == .macro_param_no_expand) {
            if (idx > 0 and (toks[idx - 1].id == .period or toks[idx - 1].id == .arrow)) continue;
            var l = idx;
            var r = idx + 1;
            while (true) {
                while (l > 0 and r < toks.len and toks[l - 1].id == .l_paren and toks[r].id == .r_paren) {
                    l -= 1;
                    r += 1;
                }
                if (r + 1 < toks.len and toks[r].id == .period) {
                    r += 2;
                    continue;
                }
                break;
            }
            if (l > 0 and toks[l - 1].id == .asterisk) continue;
            if (r < toks.len and (toks[r].id == .arrow or toks[r].id == .l_bracket)) continue;

            const prev_inc = l > 0 and (toks[l - 1].id == .plus_plus or toks[l - 1].id == .minus_minus);
            const next_mut = r < toks.len and (toks[r].id == .plus_plus or toks[r].id == .minus_minus or assignOpTag(toks[r].id) != null);
            if (prev_inc or next_mut) {
                if (tok.end < 64) mask |= (@as(u64, 1) << @intCast(tok.end));
            }
        } else if (isAsmKw(tok.id)) {
            var k = idx + 1;
            while (k < toks.len and (isVolatileKw(toks[k].id) or toks[k].id == .keyword_inline or toks[k].id == .keyword_goto)) : (k += 1) {}
            if (k >= toks.len or toks[k].id != .l_paren) continue;
            k += 1;
            while (k < toks.len and toks[k].id == .string_literal) : (k += 1) {}
            if (k >= toks.len or toks[k].id != .colon) continue;
            k += 1;
            var bracket_depth: usize = 0;
            while (k < toks.len) {
                const tid = toks[k].id;
                if (bracket_depth == 0 and (tid == .colon or tid == .colon_colon or tid == .r_paren or tid == .eof)) break;
                switch (tid) {
                    .l_bracket => bracket_depth += 1,
                    .r_bracket => bracket_depth -|= 1,
                    .l_paren => if (bracket_depth == 0) {
                        var end_k = k + 1;
                        var pdepth: usize = 1;
                        while (end_k < toks.len and pdepth > 0) : (end_k += 1) {
                            if (toks[end_k].id == .l_paren) pdepth += 1 else if (toks[end_k].id == .r_paren) pdepth -= 1;
                        }
                        if (pdepth == 0) {
                            if (unwrapSingleMacroParam(toks, k + 1, end_k - 1)) |p_idx| {
                                if (p_idx < 64) mask |= (@as(u64, 1) << @intCast(p_idx));
                            }
                            k = end_k;
                            continue;
                        }
                    },
                    else => {},
                }
                k += 1;
            }
        } else if ((tok.id == .identifier or tok.id == .extended_identifier) and
            idx + 1 < toks.len and toks[idx + 1].id == .l_paren)
        {
            const callee_name = mt.source[tok.start..tok.end];
            const callee_mask = mt.t.ptr_promoted_macros.get(callee_name) orelse continue;
            var k = idx + 2;
            var depth: usize = 1;
            var arg_idx: u64 = 0;
            var arg_start = k;
            while (k < toks.len and depth > 0) : (k += 1) {
                switch (toks[k].id) {
                    .l_paren => depth += 1,
                    .r_paren => {
                        depth -= 1;
                        if (depth == 0) {
                            if (arg_idx < 64 and (callee_mask & (@as(u64, 1) << @intCast(arg_idx))) != 0) {
                                if (unwrapSingleMacroParam(toks, arg_start, k)) |p_idx| {
                                    if (p_idx < 64) mask |= (@as(u64, 1) << @intCast(p_idx));
                                }
                            }
                            break;
                        }
                    },
                    .comma => if (depth == 1) {
                        if (arg_idx < 64 and (callee_mask & (@as(u64, 1) << @intCast(arg_idx))) != 0) {
                            if (unwrapSingleMacroParam(toks, arg_start, k)) |p_idx| {
                                if (p_idx < 64) mask |= (@as(u64, 1) << @intCast(p_idx));
                            }
                        }
                        arg_idx += 1;
                        arg_start = k + 1;
                    },
                    else => {},
                }
            }
        }
    }
    return mask;
}

fn tokSlice(mt: *const MacroTranslator) []const u8 {
    const tok = mt.tokens[mt.i];
    return mt.source[tok.start..tok.end];
}

fn startsAsmInvocation(mt: *const MacroTranslator) bool {
    if (!isAsmKw(mt.peek())) return false;
    var k = mt.i + 1;
    while (k < mt.tokens.len) : (k += 1) {
        const id = mt.tokens[k].id;
        if (isVolatileKw(id) or id == .keyword_inline or id == .keyword_goto) continue;
        return id == .l_paren;
    }
    return false;
}

fn startsMacroStmt(mt: *const MacroTranslator) bool {
    return switch (mt.peek()) {
        .keyword_do, .l_brace, .keyword_if, .keyword_while, .keyword_return, .semicolon => true,
        else => mt.startsAsmInvocation(),
    };
}

pub fn transFnMacro(mt: *MacroTranslator) ParseError!void {
    mt.mut_param_mask = mt.computeMutatedParamMask();

    var block_scope = try Scope.Block.init(mt.t, &mt.t.global_scope.base, false);
    defer block_scope.deinit();
    const scope = &block_scope.base;

    const fn_params = try mt.t.arena.alloc(ast.Payload.Param, mt.macro.params.len);
    for (fn_params, mt.macro.params) |*param, param_name| {
        const mangled_name = try block_scope.makeMangledName(param_name);
        param.* = .{
            .is_noalias = false,
            .name = mangled_name,
            .type = ZigTag.@"anytype".init(),
        };
        try block_scope.discardVariable(mangled_name);
    }

    // #define FOO(x)
    if (mt.peek() == .eof) {
        try block_scope.statements.append(mt.t.gpa, ZigTag.return_void.init());

        const fn_decl = try ZigTag.pub_inline_fn.create(mt.t.arena, .{
            .name = mt.name,
            .params = fn_params,
            .return_type = ZigTag.void_type.init(),
            .body = try block_scope.complete(),
        });
        try mt.t.addTopLevelDecl(mt.name, fn_decl);
        return;
    }

    if (mt.startsMacroStmt()) {
        while (mt.peek() != .eof) {
            try mt.parseCMacroStmt(&block_scope);
        }
        const fn_decl = try ZigTag.pub_inline_fn.create(mt.t.arena, .{
            .name = mt.name,
            .params = fn_params,
            .return_type = ZigTag.void_type.init(),
            .body = try block_scope.complete(),
        });
        try mt.t.addTopLevelDecl(mt.name, fn_decl);
        if (mt.mut_param_mask != 0) try mt.t.ptr_promoted_macros.put(mt.t.gpa, mt.name, mt.mut_param_mask);
        return;
    }

    const save_i = mt.i;
    const expr = try mt.parseCExprMode(scope, false);
    if (mt.peek() == .semicolon) {
        mt.i = save_i;
        while (mt.peek() != .eof) {
            try mt.parseCMacroStmt(&block_scope);
        }
        const fn_decl = try ZigTag.pub_inline_fn.create(mt.t.arena, .{
            .name = mt.name,
            .params = fn_params,
            .return_type = ZigTag.void_type.init(),
            .body = try block_scope.complete(),
        });
        try mt.t.addTopLevelDecl(mt.name, fn_decl);
        if (mt.mut_param_mask != 0) try mt.t.ptr_promoted_macros.put(mt.t.gpa, mt.name, mt.mut_param_mask);
        return;
    }
    const last = mt.peek();
    if (last != .eof) {
        try mt.fail("unable to translate C expr: unexpected token '{s}'", .{last.symbol()});
        return error.ParseError;
    }

    if (isVoidMacroNode(expr)) {
        try block_scope.statements.append(mt.t.gpa, expr);
        const fn_decl = try ZigTag.pub_inline_fn.create(mt.t.arena, .{
            .name = mt.name,
            .params = fn_params,
            .return_type = ZigTag.void_type.init(),
            .body = try block_scope.complete(),
        });
        try mt.t.addTopLevelDecl(mt.name, fn_decl);
        if (mt.mut_param_mask != 0) try mt.t.ptr_promoted_macros.put(mt.t.gpa, mt.name, mt.mut_param_mask);
        return;
    }

    // Unwrap outer expression-valued assignment block `((REG) |= (BIT))` into a void statement macro
    // so Zig callers can invoke `SET_BIT(&reg, mask);` without unused-value errors.
    if (expr.castTag(.block)) |blk_node| {
        const blk_stmts = blk_node.data.stmts;
        if (blk_stmts.len == 2 and blk_stmts[1].tag() == .break_val and isVoidMacroNode(blk_stmts[0])) {
            try block_scope.statements.append(mt.t.gpa, blk_stmts[0]);
            const fn_decl = try ZigTag.pub_inline_fn.create(mt.t.arena, .{
                .name = mt.name,
                .params = fn_params,
                .return_type = ZigTag.void_type.init(),
                .body = try block_scope.complete(),
            });
            try mt.t.addTopLevelDecl(mt.name, fn_decl);
            if (mt.mut_param_mask != 0) try mt.t.ptr_promoted_macros.put(mt.t.gpa, mt.name, mt.mut_param_mask);
            return;
        }
    }

    const typeof_arg = if (expr.castTag(.block)) |some| blk: {
        if (blockHasVarDecl(some)) break :blk expr;
        const stmts = some.data.stmts;
        if (stmts.len == 0) break :blk expr;
        const blk_last = stmts[stmts.len - 1];
        const br = blk_last.castTag(.break_val) orelse break :blk expr;
        break :blk br.data.val;
    } else expr;

    const return_type = ret: {
        if (typeof_arg.castTag(.helper_call)) |some| {
            if (std.mem.eql(u8, some.data.name, "cast")) {
                break :ret some.data.args[0];
            }
        }
        if (typeof_arg.castTag(.std_mem_zeroinit)) |some| break :ret some.data.lhs;
        if (typeof_arg.castTag(.std_mem_zeroes)) |some| break :ret some.data;
        break :ret try ZigTag.typeof.create(mt.t.arena, typeof_arg);
    };

    const return_expr = try ZigTag.@"return".create(mt.t.arena, expr);
    try block_scope.statements.append(mt.t.gpa, return_expr);

    const fn_decl = try ZigTag.pub_inline_fn.create(mt.t.arena, .{
        .name = mt.name,
        .params = fn_params,
        .return_type = return_type,
        .body = try block_scope.complete(),
    });
    try mt.t.addTopLevelDecl(mt.name, fn_decl);
    if (mt.mut_param_mask != 0) try mt.t.ptr_promoted_macros.put(mt.t.gpa, mt.name, mt.mut_param_mask);
}

pub fn transMacro(mt: *MacroTranslator) ParseError!void {
    const scope = &mt.t.global_scope.base;

    // Check if the macro only uses other blank macros.
    while (true) {
        switch (mt.peek()) {
            .identifier, .extended_identifier => {
                if (mt.t.global_scope.blank_macros.contains(mt.tokSlice())) {
                    mt.i += 1;
                    continue;
                }
            },
            .eof, .nl => {
                try mt.t.global_scope.blank_macros.put(mt.t.gpa, mt.name, {});
                const init_node = try ZigTag.string_literal.create(mt.t.arena, "\"\"");
                const var_decl = try ZigTag.pub_var_simple.create(mt.t.arena, .{ .name = mt.name, .init = init_node });
                try mt.t.addTopLevelDecl(mt.name, var_decl);
                return;
            },
            else => {},
        }
        break;
    }

    if (mt.startsMacroStmt()) {
        var block_scope = try Scope.Block.init(mt.t, scope, false);
        defer block_scope.deinit();
        while (mt.peek() != .eof) {
            try mt.parseCMacroStmt(&block_scope);
        }
        const fn_decl = try ZigTag.pub_inline_fn.create(mt.t.arena, .{
            .name = mt.name,
            .params = &.{},
            .return_type = ZigTag.void_type.init(),
            .body = try block_scope.complete(),
        });
        try mt.t.addTopLevelDecl(mt.name, fn_decl);
        return;
    }

    const init_node = try mt.parseCExpr(scope);
    const last = mt.peek();
    if (last != .eof) {
        try mt.fail("unable to translate C expr: unexpected token '{s}'", .{last.symbol()});
        return error.ParseError;
    }

    const node = node: {
        const var_decl = try ZigTag.pub_var_simple.create(mt.t.arena, .{ .name = mt.name, .init = init_node });

        if (mt.t.getFnProto(var_decl)) |proto_node| {
            // If a macro aliases a global variable which is a function pointer, we conclude that
            // the macro is intended to represent a function that assumes the function pointer
            // variable is non-null and calls it.
            break :node try mt.createMacroFn(mt.name, var_decl, proto_node);
        } else if (mt.refs_var_decl) {
            const return_type = try ZigTag.typeof.create(mt.t.arena, init_node);
            const return_expr = try ZigTag.@"return".create(mt.t.arena, init_node);
            const block = try ZigTag.block_single.create(mt.t.arena, return_expr);

            const loc_str = try mt.t.locStr(mt.macro.loc);
            const value = try std.fmt.allocPrint(mt.t.arena, "\n// {s}: warning: macro '{s}' contains a runtime value, translated to function", .{ loc_str, mt.name });
            try scope.appendNode(try ZigTag.warning.create(mt.t.arena, value));

            break :node try ZigTag.pub_inline_fn.create(mt.t.arena, .{
                .name = mt.name,
                .params = &.{},
                .return_type = return_type,
                .body = block,
            });
        }

        break :node var_decl;
    };

    try mt.t.addTopLevelDecl(mt.name, node);
}

fn createMacroFn(mt: *MacroTranslator, name: []const u8, ref: ZigNode, proto_alias: *ast.Payload.Func) !ZigNode {
    const gpa = mt.t.gpa;
    const arena = mt.t.arena;
    var fn_params: std.ArrayList(ast.Payload.Param) = .empty;
    defer fn_params.deinit(gpa);

    var block_scope = try Scope.Block.init(mt.t, &mt.t.global_scope.base, false);
    defer block_scope.deinit();

    for (proto_alias.data.params) |param| {
        const param_name = try block_scope.makeMangledName(param.name orelse "arg");

        try fn_params.append(gpa, .{
            .name = param_name,
            .type = param.type,
            .is_noalias = param.is_noalias,
        });
    }

    const init = if (ref.castTag(.var_decl)) |v|
        v.data.init.?
    else if (ref.castTag(.var_simple) orelse ref.castTag(.pub_var_simple)) |v|
        v.data.init
    else
        unreachable;

    const unwrap_expr = try ZigTag.unwrap.create(arena, init);
    const args = try arena.alloc(ZigNode, fn_params.items.len);
    for (fn_params.items, 0..) |param, i| {
        args[i] = try ZigTag.identifier.create(arena, param.name.?);
    }
    const call_expr = try ZigTag.call.create(arena, .{
        .lhs = unwrap_expr,
        .args = args,
    });
    const return_expr = try ZigTag.@"return".create(arena, call_expr);
    const block = try ZigTag.block_single.create(arena, return_expr);

    return ZigTag.pub_inline_fn.create(arena, .{
        .name = name,
        .params = try arena.dupe(ast.Payload.Param, fn_params.items),
        .return_type = proto_alias.data.return_type,
        .body = block,
    });
}

fn parseCExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    return mt.parseCExprMode(scope, true);
}

fn parseCExprMode(mt: *MacroTranslator, scope: *Scope, value_used: bool) ParseError!ZigNode {
    const arena = mt.t.arena;
    var block_scope = try Scope.Block.init(mt.t, scope, true);
    defer block_scope.deinit();

    const first = try mt.parseCAssignExpr(&block_scope.base, value_used);
    if (!mt.eat(.comma)) return first;

    var last = first;
    while (true) {
        if (!isVoidMacroNode(last)) {
            const ignore = try ZigTag.discard.create(arena, .{ .should_skip = false, .value = last });
            try block_scope.statements.append(mt.t.gpa, ignore);
        } else {
            try block_scope.statements.append(mt.t.gpa, last);
        }

        last = try mt.parseCAssignExpr(&block_scope.base, value_used);
        if (!mt.eat(.comma)) break;
    }

    if (!value_used and isVoidMacroNode(last)) {
        try block_scope.statements.append(mt.t.gpa, last);
        block_scope.label = null;
        return try block_scope.complete();
    }

    const break_node = try ZigTag.break_val.create(arena, .{
        .label = block_scope.label,
        .val = last,
    });
    try block_scope.statements.append(mt.t.gpa, break_node);
    return try block_scope.complete();
}

fn isValidMacroLvalue(node: ZigNode) bool {
    return switch (node.tag()) {
        .identifier, .deref, .field_access, .array_access => true,
        else => false,
    };
}

fn parseCAssignExpr(mt: *MacroTranslator, scope: *Scope, value_used: bool) ParseError!ZigNode {
    const old_vu = mt.value_used;
    mt.value_used = true;
    defer mt.value_used = old_vu;

    const lhs = try mt.parseCCondExpr(scope);
    const op_id = mt.peek();
    const assign_tag = assignOpTag(op_id) orelse return lhs;
    if (!isValidMacroLvalue(lhs)) {
        try mt.fail("unable to translate C expr: invalid assignment target", .{});
        return error.ParseError;
    }
    mt.i += 1;

    const rhs = try mt.parseCAssignExpr(scope, true);
    const arena = mt.t.arena;

    const rhs_casted = if (assign_tag == .shl_assign or assign_tag == .shr_assign)
        try ZigTag.int_cast.create(arena, rhs)
    else blk: {
        const typeof_lhs = try ZigTag.typeof.create(arena, lhs);
        break :blk try mt.t.createHelperCallNode(.cast, &.{ typeof_lhs, rhs });
    };

    const assign_node = try mt.t.createBinOpNode(assign_tag, lhs, rhs_casted);
    if (!value_used) return assign_node;

    var blk = try Scope.Block.init(mt.t, scope, true);
    defer blk.deinit();
    try blk.statements.append(mt.t.gpa, assign_node);
    try blk.statements.append(mt.t.gpa, try ZigTag.break_val.create(arena, .{
        .label = blk.label,
        .val = lhs,
    }));
    return try blk.complete();
}

fn parseCNumLit(mt: *MacroTranslator) ParseError!ZigNode {
    const arena = mt.t.arena;
    const lit_bytes = mt.tokSlice();
    mt.i += 1;

    // +3 for prefix and +2 for suffix
    var bytes = try std.ArrayList(u8).initCapacity(arena, lit_bytes.len + 3 + 2);

    const allow_msvc_suffixes = mt.t.comp.langopts.allowFixedSizedIntSuffixes();
    const prefix = aro.Tokenizer.number_literal.Prefix.fromString(lit_bytes, allow_msvc_suffixes);
    switch (prefix) {
        .binary => bytes.appendSliceAssumeCapacity("0b"),
        .octal => bytes.appendSliceAssumeCapacity("0o"),
        .hex => bytes.appendSliceAssumeCapacity("0x"),
        .decimal => {},
    }

    const after_prefix = lit_bytes[prefix.stringLen()..];
    const after_int = for (after_prefix, 0..) |c, i| switch (c) {
        '.' => {
            if (i == 0) {
                bytes.appendAssumeCapacity('0');
            }
            break after_prefix[i..];
        },
        'e', 'E' => {
            if (prefix != .hex) break after_prefix[i..];
            bytes.appendAssumeCapacity(c);
        },
        'p', 'P' => break after_prefix[i..],
        '0'...'9', 'a'...'d', 'A'...'D', 'f', 'F' => {
            if (!prefix.digitAllowed(c)) break after_prefix[i..];
            bytes.appendAssumeCapacity(c);
        },
        '\'' => {
            bytes.appendAssumeCapacity('_');
        },
        else => break after_prefix[i..],
    } else "";

    const after_frac = frac: {
        if (after_int.len == 0 or after_int[0] != '.') break :frac after_int;
        bytes.appendAssumeCapacity('.');
        for (after_int[1..], 1..) |c, i| {
            if (c == '\'') {
                bytes.appendAssumeCapacity('_');
                continue;
            }
            if (!prefix.digitAllowed(c)) break :frac after_int[i..];
            bytes.appendAssumeCapacity(c);
        }
        break :frac "";
    };

    const suffix_str = exponent: {
        if (after_frac.len == 0) break :exponent after_frac;
        switch (after_frac[0]) {
            'e', 'E' => {},
            'p', 'P' => if (prefix != .hex) break :exponent after_frac,
            else => break :exponent after_frac,
        }
        bytes.appendAssumeCapacity(after_frac[0]);
        for (after_frac[1..], 1..) |c, i| switch (c) {
            '+', '-', '0'...'9' => {
                bytes.appendAssumeCapacity(c);
            },
            '\'' => {
                bytes.appendAssumeCapacity('_');
            },
            else => break :exponent after_frac[i..],
        };
        break :exponent "";
    };

    const is_float = after_int.len != suffix_str.len;
    const suffix = aro.Tokenizer.number_literal.Suffix.fromString(suffix_str, if (is_float) .float else .int, allow_msvc_suffixes) orelse {
        try mt.fail("invalid number suffix: '{s}'", .{suffix_str});
        return error.ParseError;
    };
    if (suffix.isImaginary()) {
        try mt.fail("TODO: imaginary literals", .{});
        return error.ParseError;
    }
    if (suffix.isBitInt()) {
        try mt.fail("TODO: _BitInt literals", .{});
        return error.ParseError;
    }

    if (is_float) {
        const type_node = try ZigTag.type.create(arena, switch (suffix) {
            .F16 => "f16",
            .F, .F32 => "f32",
            .None, .F32x, .F64 => "f64",
            .L, .F64x => "c_longdouble",
            .W => "f80",
            .Q, .F128 => "f128",
            else => {
                try mt.fail("TODO: float literal suffix: '{s}'", .{suffix_str});
                return error.ParseError;
            },
        });
        if (bytes.last() == '.') {
            bytes.appendAssumeCapacity('0');
        } else if (mem.findAny(u8, bytes.items, ".eEpP") == null) {
            bytes.appendSliceAssumeCapacity(".0");
        }
        const rhs = try ZigTag.float_literal.create(arena, bytes.items);
        return ZigTag.as.create(arena, .{ .lhs = type_node, .rhs = rhs });
    } else {
        const type_node = try ZigTag.type.create(arena, switch (suffix) {
            .None => "c_int",
            .U => "c_uint",
            .L => "c_long",
            .UL => "c_ulong",
            .LL => "c_longlong",
            .ULL => "c_ulonglong",
            .I8 => "i8",
            .UI8 => "u8",
            .I16 => "i16",
            .UI16 => "u16",
            .I32 => "i32",
            .UI32 => "u32",
            .I64 => "i64",
            .UI64 => "u64",
            else => unreachable,
        });
        const value = std.fmt.parseInt(i128, bytes.items, 0) catch math.maxInt(i128);

        // make the output less noisy by skipping promoteIntLiteral where
        // it's guaranteed to not be required because of C standard type constraints
        const guaranteed_to_fit = switch (suffix) {
            .None => math.cast(i16, value) != null,
            .U => math.cast(u16, value) != null,
            .L => math.cast(i32, value) != null,
            .UL => math.cast(u32, value) != null,
            .LL => math.cast(i64, value) != null,
            .ULL => math.cast(u64, value) != null,
            .I8 => math.cast(i8, value) != null,
            .UI8 => math.cast(u8, value) != null,
            .I16 => math.cast(i16, value) != null,
            .UI16 => math.cast(u16, value) != null,
            .I32 => math.cast(i32, value) != null,
            .UI32 => math.cast(u32, value) != null,
            .I64 => math.cast(i64, value) != null,
            .UI64 => math.cast(u64, value) != null,
            else => unreachable,
        };

        const literal_node = try ZigTag.integer_literal.create(arena, bytes.items);
        if (guaranteed_to_fit) {
            return ZigTag.as.create(arena, .{ .lhs = type_node, .rhs = literal_node });
        } else {
            return mt.t.createHelperCallNode(.promoteIntLiteral, &.{ type_node, literal_node, try ZigTag.enum_literal.create(arena, @tagName(prefix)) });
        }
    }
}

fn zigifyEscapeSequences(mt: *MacroTranslator, slice: []const u8) ![]const u8 {
    var source = slice;
    for (source, 0..) |c, i| {
        if (c == '\"' or c == '\'') {
            source = source[i..];
            break;
        }
    }
    for (source) |c| {
        if (c == '\\' or c == '\t') {
            break;
        }
    } else return source;
    const bytes = try mt.t.arena.alloc(u8, source.len * 2);
    var state: enum {
        start,
        escape,
        hex,
        octal,
    } = .start;
    var i: usize = 0;
    var count: u8 = 0;
    var num: u8 = 0;
    for (source) |c| {
        switch (state) {
            .escape => {
                switch (c) {
                    'n', 'r', 't', '\\', '\'', '\"' => {
                        bytes[i] = c;
                    },
                    '0'...'7' => {
                        count += 1;
                        num += c - '0';
                        state = .octal;
                        bytes[i] = 'x';
                    },
                    'x' => {
                        state = .hex;
                        bytes[i] = 'x';
                    },
                    'a' => {
                        bytes[i] = 'x';
                        i += 1;
                        bytes[i] = '0';
                        i += 1;
                        bytes[i] = '7';
                    },
                    'b' => {
                        bytes[i] = 'x';
                        i += 1;
                        bytes[i] = '0';
                        i += 1;
                        bytes[i] = '8';
                    },
                    'f' => {
                        bytes[i] = 'x';
                        i += 1;
                        bytes[i] = '0';
                        i += 1;
                        bytes[i] = 'C';
                    },
                    'v' => {
                        bytes[i] = 'x';
                        i += 1;
                        bytes[i] = '0';
                        i += 1;
                        bytes[i] = 'B';
                    },
                    '?' => {
                        i -= 1;
                        bytes[i] = '?';
                    },
                    'u', 'U' => {
                        try mt.fail("macro tokenizing failed: TODO unicode escape sequences", .{});
                        return error.ParseError;
                    },
                    else => {
                        try mt.fail("macro tokenizing failed: unknown escape sequence", .{});
                        return error.ParseError;
                    },
                }
                i += 1;
                if (state == .escape)
                    state = .start;
            },
            .start => {
                if (c == '\t') {
                    bytes[i] = '\\';
                    i += 1;
                    bytes[i] = 't';
                    i += 1;
                    continue;
                }
                if (c == '\\') {
                    state = .escape;
                }
                bytes[i] = c;
                i += 1;
            },
            .hex => {
                switch (c) {
                    '0'...'9' => {
                        num = std.math.mul(u8, num, 16) catch {
                            try mt.fail("macro tokenizing failed: hex literal overflowed", .{});
                            return error.ParseError;
                        };
                        num += c - '0';
                    },
                    'a'...'f' => {
                        num = std.math.mul(u8, num, 16) catch {
                            try mt.fail("macro tokenizing failed: hex literal overflowed", .{});
                            return error.ParseError;
                        };
                        num += c - 'a' + 10;
                    },
                    'A'...'F' => {
                        num = std.math.mul(u8, num, 16) catch {
                            try mt.fail("macro tokenizing failed: hex literal overflowed", .{});
                            return error.ParseError;
                        };
                        num += c - 'A' + 10;
                    },
                    else => {
                        i += std.fmt.printInt(bytes[i..], num, 16, .lower, .{ .fill = '0', .width = 2 });
                        num = 0;
                        if (c == '\\')
                            state = .escape
                        else
                            state = .start;
                        bytes[i] = c;
                        i += 1;
                    },
                }
            },
            .octal => {
                const accept_digit = switch (c) {
                    // The maximum length of a octal literal is 3 digits
                    '0'...'7' => count < 3,
                    else => false,
                };

                if (accept_digit) {
                    count += 1;
                    num = std.math.mul(u8, num, 8) catch {
                        try mt.fail("macro tokenizing failed: octal literal overflowed", .{});
                        return error.ParseError;
                    };
                    num += c - '0';
                } else {
                    i += std.fmt.printInt(bytes[i..], num, 16, .lower, .{ .fill = '0', .width = 2 });
                    num = 0;
                    count = 0;
                    if (c == '\\')
                        state = .escape
                    else
                        state = .start;
                    bytes[i] = c;
                    i += 1;
                }
            },
        }
    }
    if (state == .hex or state == .octal) {
        i += std.fmt.printInt(bytes[i..], num, 16, .lower, .{ .fill = '0', .width = 2 });
    }

    return bytes[0..i];
}

/// non-ASCII characters (mt > 127) are also treated as non-printable by fmtSliceEscapeLower.
/// If a C string literal or char literal in a macro is not valid UTF-8, we need to escape
/// non-ASCII characters so that the Zig source we output will itself be UTF-8.
fn escapeUnprintables(mt: *MacroTranslator) ![]const u8 {
    const slice = mt.tokSlice();
    mt.i += 1;

    const zigified = try mt.zigifyEscapeSequences(slice);
    if (std.unicode.utf8ValidateSlice(zigified)) return zigified;

    const formatter = std.ascii.hexEscape(zigified, .lower);
    const encoded_size = @as(usize, @intCast(std.fmt.count("{f}", .{formatter})));
    const output = try mt.t.arena.alloc(u8, encoded_size);
    return std.fmt.bufPrint(output, "{f}", .{formatter}) catch |err| switch (err) {
        error.NoSpaceLeft => unreachable,
        else => |e| return e,
    };
}

fn parseCPrimaryExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    const arena = mt.t.arena;
    const gpa = mt.t.gpa;
    const tok = mt.peek();
    switch (tok) {
        .char_literal,
        .char_literal_utf_8,
        .char_literal_utf_16,
        .char_literal_utf_32,
        .char_literal_wide,
        => {
            const slice = mt.tokSlice();
            if (slice[0] != '\'' or slice[1] == '\\' or slice.len == 3) {
                return ZigTag.char_literal.create(arena, try mt.escapeUnprintables());
            } else {
                mt.i += 1;

                const str = try std.fmt.allocPrint(arena, "0x{x}", .{slice[1 .. slice.len - 1]});
                return ZigTag.integer_literal.create(arena, str);
            }
        },
        .string_literal,
        .string_literal_utf_16,
        .string_literal_utf_8,
        .string_literal_utf_32,
        .string_literal_wide,
        => return ZigTag.string_literal.create(arena, try mt.escapeUnprintables()),
        .pp_num => return mt.parseCNumLit(),
        .l_paren => {
            mt.i += 1;
            if (mt.eat(.l_brace)) {
                return try mt.parseCStmtExpr(scope);
            }
            const inner_node = try mt.parseCExprMode(scope, mt.value_used);

            try mt.expect(.r_paren);
            return inner_node;
        },
        .macro_param, .macro_param_no_expand => {
            const param_idx = mt.tokens[mt.i].end;
            const param = mt.macro.params[param_idx];
            mt.i += 1;

            const mangled_name = scope.getAlias(param) orelse param;
            const ident = try ZigTag.identifier.create(arena, mangled_name);
            if (param_idx < 64 and (mt.mut_param_mask & (@as(u64, 1) << @intCast(param_idx))) != 0) {
                return try ZigTag.deref.create(arena, ident);
            }
            return ident;
        },
        .identifier, .extended_identifier => {
            const slice = mt.tokSlice();
            mt.i += 1;

            const mangled_name = scope.getAlias(slice) orelse slice;
            if (Translator.builtin_typedef_map.get(mangled_name)) |ty| {
                return ZigTag.type.create(arena, ty);
            }
            if (builtins.map.get(mangled_name)) |builtin| {
                const builtin_identifier = try ZigTag.identifier.create(arena, "__builtin");
                return ZigTag.field_access.create(arena, .{
                    .lhs = builtin_identifier,
                    .field_name = builtin.name,
                });
            }
            if (!mt.t.isKnownMacroIdent(scope, slice)) {
                try mt.fail("unable to translate macro: undefined identifier `{s}`", .{slice});
                return error.ParseError;
            }

            const identifier = try ZigTag.identifier.create(arena, mangled_name);
            scope.skipVariableDiscard(mangled_name);
            refs_var: {
                const ident_node = mt.t.global_scope.sym_table.get(slice) orelse break :refs_var;
                const var_decl_node = ident_node.castTag(.var_decl) orelse break :refs_var;
                if (!var_decl_node.data.is_const) mt.refs_var_decl = true;
            }
            return identifier;
        },
        .keyword_generic => {
            mt.i += 1;

            try mt.expect(.l_paren);
            const param = try mt.parseCCondExpr(scope);
            const typeof_param = try ZigTag.typeof.create(arena, param);
            try mt.expect(.comma);

            var cases: std.ArrayList(ZigNode) = .empty;
            defer cases.deinit(gpa);
            var has_default = false;
            while (true) {
                const case = if (mt.eat(.keyword_default)) blk: {
                    has_default = true;
                    try mt.expect(.colon);
                    const expr = try mt.parseCCondExpr(scope);
                    break :blk try ZigTag.switch_else.create(arena, expr);
                } else blk: {
                    const case_type = try mt.parseCTypeName(scope) orelse {
                        try mt.fail("unable to translate C expr: expected type instead got '{s}'", .{mt.peek().symbol()});
                        return error.ParseError;
                    };
                    try mt.expect(.colon);
                    const expr = try mt.parseCCondExpr(scope);
                    break :blk try ZigTag.switch_prong.create(arena, .{
                        .cases = try arena.dupe(ZigNode, &.{case_type}),
                        .cond = expr,
                    });
                };
                try cases.append(gpa, case);
                if (!mt.eat(.comma)) break;
            }
            try mt.expect(.r_paren);

            if (!has_default) try cases.append(gpa, try ZigTag.switch_else.create(
                arena,
                try ZigTag.@"comptime".create(arena, ZigTag.@"unreachable".init()),
            ));

            const sw = try ZigTag.@"switch".create(arena, .{
                .cond = typeof_param,
                .cases = try arena.dupe(ZigNode, cases.items),
            });
            return sw;
        },
        else => {},
    }

    // for handling type macros (EVIL)
    // TODO maybe detect and treat type macros as typedefs in parseCSpecifierQualifierList?
    if (try mt.parseCTypeName(scope)) |type_name| {
        return type_name;
    }

    try mt.fail("unable to translate C expr: unexpected token '{s}'", .{tok.symbol()});
    return error.ParseError;
}

fn macroIntFromBool(mt: *MacroTranslator, node: ZigNode) !ZigNode {
    if (!node.isBoolRes()) return node;

    return ZigTag.int_from_bool.create(mt.t.arena, node);
}

fn macroIntToBool(mt: *MacroTranslator, node: ZigNode) !ZigNode {
    if (node.isBoolRes()) return node;

    if (node.tag() == .string_literal) {
        // @intFromPtr(node) != 0
        const int_from_ptr = try ZigTag.int_from_ptr.create(mt.t.arena, node);
        return ZigTag.not_equal.create(mt.t.arena, .{ .lhs = int_from_ptr, .rhs = ZigTag.zero_literal.init() });
    }
    // node != 0
    return ZigTag.not_equal.create(mt.t.arena, .{ .lhs = node, .rhs = ZigTag.zero_literal.init() });
}

fn parseCCondExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    const condition = try mt.parseCOrExpr(scope);
    if (!mt.eat(.question_mark)) return condition;
    const bool_ty = try ZigTag.type.create(mt.t.arena, "bool");
    const node = try mt.t.createHelperCallNode(.cast, &.{ bool_ty, condition });

    const then_body = try mt.parseCOrExpr(scope);
    try mt.expect(.colon);
    const else_body = try mt.parseCCondExpr(scope);
    return ZigTag.@"if".create(mt.t.arena, .{ .cond = node, .then = then_body, .@"else" = else_body });
}

fn parseCOrExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCAndExpr(scope);
    while (mt.eat(.pipe_pipe)) {
        const lhs = try mt.macroIntToBool(node);
        const rhs = try mt.macroIntToBool(try mt.parseCAndExpr(scope));
        node = try ZigTag.@"or".create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
    }
    return node;
}

fn parseCAndExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCBitOrExpr(scope);
    while (mt.eat(.ampersand_ampersand)) {
        const lhs = try mt.macroIntToBool(node);
        const rhs = try mt.macroIntToBool(try mt.parseCBitOrExpr(scope));
        node = try ZigTag.@"and".create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
    }
    return node;
}

fn parseCBitOrExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCBitXorExpr(scope);
    while (mt.eat(.pipe)) {
        const lhs = try mt.macroIntFromBool(node);
        const rhs = try mt.macroIntFromBool(try mt.parseCBitXorExpr(scope));
        node = try ZigTag.bit_or.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
    }
    return node;
}

fn parseCBitXorExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCBitAndExpr(scope);
    while (mt.eat(.caret)) {
        const lhs = try mt.macroIntFromBool(node);
        const rhs = try mt.macroIntFromBool(try mt.parseCBitAndExpr(scope));
        node = try ZigTag.bit_xor.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
    }
    return node;
}

fn parseCBitAndExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCEqExpr(scope);
    while (mt.eat(.ampersand)) {
        const lhs = try mt.macroIntFromBool(node);
        const rhs = try mt.macroIntFromBool(try mt.parseCEqExpr(scope));
        node = try ZigTag.bit_and.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
    }
    return node;
}

fn parseCEqExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCRelExpr(scope);
    while (true) {
        switch (mt.peek()) {
            .bang_equal => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCRelExpr(scope));
                node = try ZigTag.not_equal.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            .equal_equal => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCRelExpr(scope));
                node = try ZigTag.equal.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            else => return node,
        }
    }
}

fn parseCRelExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCShiftExpr(scope);
    while (true) {
        switch (mt.peek()) {
            .angle_bracket_right => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCShiftExpr(scope));
                node = try ZigTag.greater_than.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            .angle_bracket_right_equal => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCShiftExpr(scope));
                node = try ZigTag.greater_than_equal.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            .angle_bracket_left => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCShiftExpr(scope));
                node = try ZigTag.less_than.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            .angle_bracket_left_equal => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCShiftExpr(scope));
                node = try ZigTag.less_than_equal.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            else => return node,
        }
    }
}

fn parseCShiftExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCAddSubExpr(scope);
    while (true) {
        switch (mt.peek()) {
            .angle_bracket_angle_bracket_left => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCAddSubExpr(scope));
                node = try ZigTag.shl.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            .angle_bracket_angle_bracket_right => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCAddSubExpr(scope));
                node = try ZigTag.shr.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            else => return node,
        }
    }
}

fn parseCAddSubExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCMulExpr(scope);
    while (true) {
        switch (mt.peek()) {
            .plus => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCMulExpr(scope));
                node = try ZigTag.add.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            .minus => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCMulExpr(scope));
                node = try ZigTag.sub.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            else => return node,
        }
    }
}

fn parseCMulExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    var node = try mt.parseCCastExpr(scope);
    while (true) {
        switch (mt.peek()) {
            .asterisk => {
                mt.i += 1;
                switch (mt.peek()) {
                    .comma, .r_paren, .eof => {
                        // This is probably a pointer type
                        return ZigTag.c_pointer.create(mt.t.arena, .{
                            .is_const = false,
                            .is_volatile = false,
                            .is_allowzero = false,
                            .elem_type = node,
                        });
                    },
                    else => {},
                }
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCCastExpr(scope));
                node = try ZigTag.mul.create(mt.t.arena, .{ .lhs = lhs, .rhs = rhs });
            },
            .slash => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCCastExpr(scope));
                node = try mt.t.createHelperCallNode(.div, &.{ lhs, rhs });
            },
            .percent => {
                mt.i += 1;
                const lhs = try mt.macroIntFromBool(node);
                const rhs = try mt.macroIntFromBool(try mt.parseCCastExpr(scope));
                node = try mt.t.createHelperCallNode(.rem, &.{ lhs, rhs });
            },
            else => return node,
        }
    }
}

fn parseCCastExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    if (mt.eat(.l_paren)) {
        if (try mt.parseCTypeName(scope)) |type_name| {
            while (true) {
                const next_tok = mt.peek();
                if (next_tok == .r_paren) {
                    mt.i += 1;
                    break;
                }
                // Skip trailing blank defined before the RParen.
                if ((next_tok == .identifier or next_tok == .extended_identifier) and
                    mt.t.global_scope.blank_macros.contains(mt.tokSlice()))
                {
                    mt.i += 1;
                    continue;
                }

                try mt.fail(
                    "unable to translate C expr: expected ')' instead got '{s}'",
                    .{next_tok.symbol()},
                );
                return error.ParseError;
            }
            if (mt.peek() == .l_brace) {
                // initializer list
                return mt.parseCPostfixExpr(scope, type_name);
            }
            const is_void_cast = if (type_name.castTag(.type)) |tn| std.mem.eql(u8, tn.data, "anyopaque") else false;
            if (is_void_cast) {
                const old_vu = mt.value_used;
                mt.value_used = false;
                defer mt.value_used = old_vu;
                const node_to_cast = try mt.parseCCastExpr(scope);
                if (isVoidMacroNode(node_to_cast)) return node_to_cast;
                return try ZigTag.discard.create(mt.t.arena, .{ .should_skip = false, .value = node_to_cast });
            }
            const old_vu = mt.value_used;
            mt.value_used = true;
            defer mt.value_used = old_vu;
            const node_to_cast = try mt.parseCCastExpr(scope);
            return mt.t.createHelperCallNode(.cast, &.{ type_name, node_to_cast });
        }
        mt.i -= 1; // l_paren
    }
    return mt.parseCUnaryExpr(scope);
}

// allow_fail is set when unsure if we are parsing a type-name
fn parseCTypeName(mt: *MacroTranslator, scope: *Scope) ParseError!?ZigNode {
    const save_i = mt.i;
    var is_const = false;
    var is_volatile = false;
    while (true) {
        const id = mt.peek();
        if (isConstKw(id)) {
            is_const = true;
        } else if (isVolatileKw(id)) {
            is_volatile = true;
        } else if (isRestrictKw(id)) {
            // restrict has no pointee qualifier in Zig pointer types
        } else break;
        mt.i += 1;
    }

    const base = (try mt.parseCSpecifierQualifierList(scope, &is_const, &is_volatile)) orelse {
        mt.i = save_i;
        return null;
    };
    while (true) {
        const id = mt.peek();
        if (isConstKw(id)) {
            is_const = true;
        } else if (isVolatileKw(id)) {
            is_volatile = true;
        } else if (isRestrictKw(id)) {} else break;
        mt.i += 1;
    }
    return try mt.parseCAbstractDeclarator(base, is_const, is_volatile);
}

fn parseCSpecifierQualifierList(mt: *MacroTranslator, scope: *Scope, is_const: *bool, is_volatile: *bool) ParseError!?ZigNode {
    const tok = mt.peek();
    switch (tok) {
        .macro_param, .macro_param_no_expand => {
            const param = mt.macro.params[mt.tokens[mt.i].end];

            // Assume that this is only a cast if the next token is ')'
            // e.g. param)identifier
            if (mt.tokens.len < mt.i + 3 or
                mt.tokens[mt.i + 1].id != .r_paren or
                mt.tokens[mt.i + 2].id != .identifier)
                return null;

            mt.i += 1;
            const mangled_name = scope.getAlias(param) orelse param;
            return try ZigTag.identifier.create(mt.t.arena, mangled_name);
        },
        .identifier, .extended_identifier => {
            const slice = mt.tokSlice();
            const mangled_name = scope.getAlias(slice) orelse slice;

            if (mt.t.global_scope.blank_macros.contains(slice)) {
                mt.i += 1;
                return try mt.parseCSpecifierQualifierList(scope, is_const, is_volatile);
            }

            if (mt.t.typedefs.contains(mangled_name)) {
                mt.i += 1;
                if (Translator.builtin_typedef_map.get(mangled_name)) |ty| {
                    return try ZigTag.type.create(mt.t.arena, ty);
                }
                if (builtins.map.get(mangled_name)) |builtin| {
                    const builtin_identifier = try ZigTag.identifier.create(mt.t.arena, "__builtin");
                    return try ZigTag.field_access.create(mt.t.arena, .{
                        .lhs = builtin_identifier,
                        .field_name = builtin.name,
                    });
                }

                return try ZigTag.identifier.create(mt.t.arena, mangled_name);
            }
        },
        .keyword_void => {
            mt.i += 1;
            return try ZigTag.type.create(mt.t.arena, "anyopaque");
        },
        .keyword_bool => {
            mt.i += 1;
            return try ZigTag.type.create(mt.t.arena, "bool");
        },
        .keyword_char,
        .keyword_int,
        .keyword_short,
        .keyword_long,
        .keyword_float,
        .keyword_double,
        .keyword_signed,
        .keyword_unsigned,
        .keyword_complex,
        => return try mt.parseCNumericType(is_const, is_volatile),
        .keyword_enum, .keyword_struct, .keyword_union => {
            const tag_name = mt.tokSlice();
            mt.i += 1;
            if (mt.peek() != .identifier) {
                mt.i -= 1;
                return null;
            }

            // struct Foo will be declared as struct_Foo by transRecordDecl
            const identifier = mt.tokSlice();
            try mt.expect(.identifier);

            const name = try std.fmt.allocPrint(mt.t.arena, "{s}_{s}", .{ tag_name, identifier });
            if (!mt.t.global_scope.contains(name)) {
                try mt.fail("unable to translate C expr: '{s}' not found", .{name});
                return error.ParseError;
            }

            return try ZigTag.identifier.create(mt.t.arena, name);
        },
        else => {},
    }

    return null;
}

fn parseCNumericType(mt: *MacroTranslator, is_const: *bool, is_volatile: *bool) ParseError!ZigNode {
    const KwCounter = struct {
        double: u8 = 0,
        long: u8 = 0,
        int: u8 = 0,
        float: u8 = 0,
        short: u8 = 0,
        char: u8 = 0,
        unsigned: u8 = 0,
        signed: u8 = 0,
        complex: u8 = 0,

        fn eql(self: @This(), other: @This()) bool {
            return std.meta.eql(self, other);
        }
    };

    var kw = KwCounter{};
    // prevent overflow
    var i: u8 = 0;
    while (i < math.maxInt(u8)) : (i += 1) {
        const id = mt.peek();
        if (isConstKw(id)) {
            is_const.* = true;
            mt.i += 1;
            continue;
        }
        if (isVolatileKw(id)) {
            is_volatile.* = true;
            mt.i += 1;
            continue;
        }
        if (isRestrictKw(id)) {
            mt.i += 1;
            continue;
        }
        switch (id) {
            .keyword_double => kw.double += 1,
            .keyword_long => kw.long += 1,
            .keyword_int => kw.int += 1,
            .keyword_float => kw.float += 1,
            .keyword_short => kw.short += 1,
            .keyword_char => kw.char += 1,
            .keyword_unsigned => kw.unsigned += 1,
            .keyword_signed => kw.signed += 1,
            .keyword_complex => kw.complex += 1,
            else => break,
        }
        mt.i += 1;
    }

    if (kw.eql(.{ .int = 1 }) or kw.eql(.{ .signed = 1 }) or kw.eql(.{ .signed = 1, .int = 1 }))
        return ZigTag.type.create(mt.t.arena, "c_int");

    if (kw.eql(.{ .unsigned = 1 }) or kw.eql(.{ .unsigned = 1, .int = 1 }))
        return ZigTag.type.create(mt.t.arena, "c_uint");

    if (kw.eql(.{ .long = 1 }) or kw.eql(.{ .signed = 1, .long = 1 }) or kw.eql(.{ .long = 1, .int = 1 }) or kw.eql(.{ .signed = 1, .long = 1, .int = 1 }))
        return ZigTag.type.create(mt.t.arena, "c_long");

    if (kw.eql(.{ .unsigned = 1, .long = 1 }) or kw.eql(.{ .unsigned = 1, .long = 1, .int = 1 }))
        return ZigTag.type.create(mt.t.arena, "c_ulong");

    if (kw.eql(.{ .long = 2 }) or kw.eql(.{ .signed = 1, .long = 2 }) or kw.eql(.{ .long = 2, .int = 1 }) or kw.eql(.{ .signed = 1, .long = 2, .int = 1 }))
        return ZigTag.type.create(mt.t.arena, "c_longlong");

    if (kw.eql(.{ .unsigned = 1, .long = 2 }) or kw.eql(.{ .unsigned = 1, .long = 2, .int = 1 }))
        return ZigTag.type.create(mt.t.arena, "c_ulonglong");

    if (kw.eql(.{ .signed = 1, .char = 1 }))
        return ZigTag.type.create(mt.t.arena, "i8");

    if (kw.eql(.{ .char = 1 }) or kw.eql(.{ .unsigned = 1, .char = 1 }))
        return ZigTag.type.create(mt.t.arena, "u8");

    if (kw.eql(.{ .short = 1 }) or kw.eql(.{ .signed = 1, .short = 1 }) or kw.eql(.{ .short = 1, .int = 1 }) or kw.eql(.{ .signed = 1, .short = 1, .int = 1 }))
        return ZigTag.type.create(mt.t.arena, "c_short");

    if (kw.eql(.{ .unsigned = 1, .short = 1 }) or kw.eql(.{ .unsigned = 1, .short = 1, .int = 1 }))
        return ZigTag.type.create(mt.t.arena, "c_ushort");

    if (kw.eql(.{ .float = 1 }))
        return ZigTag.type.create(mt.t.arena, "f32");

    if (kw.eql(.{ .double = 1 }))
        return ZigTag.type.create(mt.t.arena, "f64");

    if (kw.eql(.{ .long = 1, .double = 1 })) {
        try mt.fail("unable to translate: TODO long double", .{});
        return error.ParseError;
    }

    if (kw.eql(.{ .float = 1, .complex = 1 })) {
        try mt.fail("unable to translate: TODO _Complex", .{});
        return error.ParseError;
    }

    if (kw.eql(.{ .double = 1, .complex = 1 })) {
        try mt.fail("unable to translate: TODO _Complex", .{});
        return error.ParseError;
    }

    if (kw.eql(.{ .long = 1, .double = 1, .complex = 1 })) {
        try mt.fail("unable to translate: TODO _Complex", .{});
        return error.ParseError;
    }

    try mt.fail("unable to translate: invalid numeric type", .{});
    return error.ParseError;
}

fn parseCAbstractDeclarator(mt: *MacroTranslator, node: ZigNode, init_const: bool, init_volatile: bool) ParseError!ZigNode {
    var cur = node;
    var ptr_const = init_const;
    var ptr_volatile = init_volatile;
    while (mt.eat(.asterisk)) {
        const is_void = if (cur.castTag(.type)) |some| std.mem.eql(u8, some.data, "anyopaque") else false;
        if (is_void) {
            const ptr = try ZigTag.single_pointer.create(mt.t.arena, .{
                .is_const = ptr_const,
                .is_volatile = ptr_volatile,
                .is_allowzero = false,
                .elem_type = cur,
            });
            cur = try ZigTag.optional_type.create(mt.t.arena, ptr);
        } else {
            cur = try ZigTag.c_pointer.create(mt.t.arena, .{
                .is_const = ptr_const,
                .is_volatile = ptr_volatile,
                .is_allowzero = false,
                .elem_type = cur,
            });
        }
        ptr_const = false;
        ptr_volatile = false;
        while (true) {
            const id = mt.peek();
            if (isConstKw(id)) {
                ptr_const = true;
            } else if (isVolatileKw(id)) {
                ptr_volatile = true;
            } else if (isRestrictKw(id)) {} else break;
            mt.i += 1;
        }
    }
    return cur;
}

fn parseCPostfixExpr(mt: *MacroTranslator, scope: *Scope, type_name: ?ZigNode) ParseError!ZigNode {
    var node = try mt.parseCPostfixExprInner(scope, type_name);
    // In C the preprocessor would handle concatting strings while expanding macros.
    // This should do approximately the same by concatting any strings and identifiers
    // after a primary or postfix expression.
    while (true) {
        switch (mt.peek()) {
            .string_literal,
            .string_literal_utf_16,
            .string_literal_utf_8,
            .string_literal_utf_32,
            .string_literal_wide,
            .macro_param,
            .macro_param_no_expand,
            => {},
            .identifier, .extended_identifier => {
                if (mt.t.global_scope.blank_macros.contains(mt.tokSlice())) {
                    mt.i += 1;
                    continue;
                }
            },
            else => break,
        }
        const rhs = try mt.parseCPostfixExprInner(scope, type_name);
        node = try ZigTag.array_cat.create(mt.t.arena, .{ .lhs = node, .rhs = rhs });
    }
    return node;
}

fn parseCPostfixExprInner(mt: *MacroTranslator, scope: *Scope, type_name: ?ZigNode) ParseError!ZigNode {
    const gpa = mt.t.gpa;
    const arena = mt.t.arena;
    var node = type_name orelse try mt.parseCPrimaryExpr(scope);
    while (true) {
        switch (mt.peek()) {
            .period => {
                mt.i += 1;
                const tok = mt.tokens[mt.i];
                if (tok.id == .macro_param or tok.id == .macro_param_no_expand) {
                    const param = mt.macro.params[tok.end];
                    mt.i += 1;

                    const mangled_name = scope.getAlias(param) orelse param;
                    const field_name = try ZigTag.identifier.create(arena, mangled_name);
                    node = try ZigTag.field_builtin.create(arena, .{ .lhs = node, .rhs = field_name });
                    continue;
                }
                const field_name = mt.tokSlice();
                try mt.expect(.identifier);

                node = try ZigTag.field_access.create(arena, .{ .lhs = node, .field_name = field_name });
            },
            .arrow => {
                mt.i += 1;
                const tok = mt.tokens[mt.i];
                if (tok.id == .macro_param or tok.id == .macro_param_no_expand) {
                    const param = mt.macro.params[tok.end];
                    mt.i += 1;

                    const mangled_name = scope.getAlias(param) orelse param;
                    const field_name = try ZigTag.identifier.create(arena, mangled_name);
                    node = try ZigTag.field_builtin.create(arena, .{ .lhs = node, .rhs = field_name });
                    continue;
                }
                const field_name = mt.tokSlice();
                try mt.expect(.identifier);

                const deref = try ZigTag.deref.create(arena, node);
                node = try ZigTag.field_access.create(arena, .{ .lhs = deref, .field_name = field_name });
            },
            .l_bracket => {
                mt.i += 1;

                const index_val = try mt.macroIntFromBool(try mt.parseCExpr(scope));
                const index = try ZigTag.as.create(arena, .{
                    .lhs = try ZigTag.type.create(arena, "usize"),
                    .rhs = try ZigTag.int_cast.create(arena, index_val),
                });
                node = try ZigTag.array_access.create(arena, .{ .lhs = node, .rhs = index });
                try mt.expect(.r_bracket);
            },
            .l_paren => {
                mt.i += 1;

                if (mt.eat(.r_paren)) {
                    node = try ZigTag.call.create(arena, .{ .lhs = node, .args = &.{} });
                } else {
                    var args: std.ArrayList(ZigNode) = .empty;
                    defer args.deinit(gpa);

                    const callee_promoted_mask: u64 = if (node.castTag(.identifier)) |id|
                        (mt.t.ptr_promoted_macros.get(id.data) orelse 0)
                    else
                        0;
                    const func_params = if (mt.t.getFnProto(node)) |func| func.data.params else &.{};
                    var arg_idx: usize = 0;
                    while (true) : (arg_idx += 1) {
                        var arg = try mt.parseCAssignExpr(scope, true);
                        if (arg_idx < 64 and (callee_promoted_mask & (@as(u64, 1) << @intCast(arg_idx))) != 0) {
                            if (arg.castTag(.deref)) |deref_node| {
                                arg = deref_node.data;
                            } else {
                                arg = try ZigTag.address_of.create(arena, arg);
                            }
                        } else if (arg_idx < func_params.len) {
                            if (func_params[arg_idx].type.castTag(.type)) |t| {
                                if (std.mem.eql(u8, t.data, "bool")) {
                                    // If a C bool function parameter has been
                                    // actually lowered to the Zig bool type,
                                    // we need to cast; likely the parameter in
                                    // the call is still int and will not
                                    // coerce.
                                    const bool_ty = try ZigTag.type.create(mt.t.arena, "bool");
                                    arg = try mt.t.createHelperCallNode(.cast, &.{ bool_ty, arg });
                                }
                            }
                        }

                        try args.append(gpa, arg);

                        const next_id = mt.peek();
                        switch (next_id) {
                            .comma => {
                                mt.i += 1;
                            },
                            .r_paren => {
                                mt.i += 1;
                                break;
                            },
                            else => {
                                try mt.fail("unable to translate C expr: expected ',' or ')' instead got '{s}'", .{next_id.symbol()});
                                return error.ParseError;
                            },
                        }
                    }
                    node = try ZigTag.call.create(arena, .{ .lhs = node, .args = try arena.dupe(ZigNode, args.items) });
                }
            },
            .l_brace => {
                mt.i += 1;

                // Check for designated field initializers
                if (mt.peek() == .period) {
                    var init_vals: std.ArrayList(ast.Payload.ContainerInitDot.Initializer) = .empty;
                    defer init_vals.deinit(gpa);

                    while (true) {
                        try mt.expect(.period);
                        const name = mt.tokSlice();
                        try mt.expect(.identifier);
                        try mt.expect(.equal);

                        const val = try mt.parseCCondExpr(scope);
                        try init_vals.append(gpa, .{ .name = name, .value = val });

                        const next_id = mt.peek();
                        switch (next_id) {
                            .comma => {
                                mt.i += 1;
                                // Check for trailing comma
                                if (mt.peek() == .r_brace) {
                                    mt.i += 1;
                                    break;
                                }
                            },
                            .r_brace => {
                                mt.i += 1;
                                break;
                            },
                            else => {
                                try mt.fail("unable to translate C expr: expected ',' or '}}' instead got '{s}'", .{next_id.symbol()});
                                return error.ParseError;
                            },
                        }
                    }
                    const tuple_node = try ZigTag.container_init_dot.create(arena, try arena.dupe(ast.Payload.ContainerInitDot.Initializer, init_vals.items));
                    node = try ZigTag.std_mem_zeroinit.create(arena, .{ .lhs = node, .rhs = tuple_node });
                    continue;
                }

                var init_vals: std.ArrayList(ZigNode) = .empty;
                defer init_vals.deinit(gpa);

                while (true) {
                    const val = try mt.parseCCondExpr(scope);
                    try init_vals.append(gpa, val);

                    const next_id = mt.peek();
                    switch (next_id) {
                        .comma => {
                            mt.i += 1;
                            // Check for trailing comma
                            if (mt.peek() == .r_brace) {
                                mt.i += 1;
                                break;
                            }
                        },
                        .r_brace => {
                            mt.i += 1;
                            break;
                        },
                        else => {
                            try mt.fail("unable to translate C expr: expected ',' or '}}' instead got '{s}'", .{next_id.symbol()});
                            return error.ParseError;
                        },
                    }
                }
                const tuple_node = try ZigTag.tuple.create(arena, try arena.dupe(ZigNode, init_vals.items));
                node = try ZigTag.std_mem_zeroinit.create(arena, .{ .lhs = node, .rhs = tuple_node });
            },
            .plus_plus, .minus_minus => {
                const op_id = mt.peek();
                mt.i += 1;
                node = try mt.buildIncDec(scope, node, op_id, false);
            },
            else => return node,
        }
    }
}

fn buildIncDec(mt: *MacroTranslator, scope: *Scope, operand: ZigNode, op_id: CToken.Id, is_pre: bool) ParseError!ZigNode {
    if (!isValidMacroLvalue(operand)) {
        try mt.fail("unable to translate C expr: invalid assignment target", .{});
        return error.ParseError;
    }
    const arena = mt.t.arena;
    const is_inc = op_id == .plus_plus;
    const zig_op: ZigTag = if (is_inc) .add_assign else .sub_assign;
    if (!mt.value_used) {
        return mt.t.createBinOpNode(zig_op, operand, ZigTag.one_literal.init());
    }
    var blk = try Scope.Block.init(mt.t, scope, true);
    defer blk.deinit();
    const ref_name = try blk.reserveMangledName("ref");
    try blk.statements.append(mt.t.gpa, try ZigTag.var_simple.create(arena, .{
        .name = ref_name,
        .init = try ZigTag.address_of.create(arena, operand),
    }));
    const ref_ident = try ZigTag.identifier.create(arena, ref_name);
    const ref_deref = try ZigTag.deref.create(arena, ref_ident);
    if (is_pre) {
        try blk.statements.append(mt.t.gpa, try mt.t.createBinOpNode(zig_op, ref_deref, ZigTag.one_literal.init()));
        try blk.statements.append(mt.t.gpa, try ZigTag.break_val.create(arena, .{
            .label = blk.label,
            .val = ref_deref,
        }));
    } else {
        const tmp_name = try blk.reserveMangledName("tmp");
        try blk.statements.append(mt.t.gpa, try ZigTag.var_simple.create(arena, .{
            .name = tmp_name,
            .init = ref_deref,
        }));
        try blk.statements.append(mt.t.gpa, try mt.t.createBinOpNode(zig_op, ref_deref, ZigTag.one_literal.init()));
        try blk.statements.append(mt.t.gpa, try ZigTag.break_val.create(arena, .{
            .label = blk.label,
            .val = try ZigTag.identifier.create(arena, tmp_name),
        }));
    }
    return try blk.complete();
}

fn decodeCStringLit(mt: *MacroTranslator, raw: []const u8) ParseError![]const u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') {
        try mt.fail("unable to translate C expr: expected string literal", .{});
        return error.ParseError;
    }
    const inner = raw[1 .. raw.len - 1];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) {
        if (inner[i] != '\\' or i + 1 >= inner.len) {
            try out.append(mt.t.arena, inner[i]);
            i += 1;
            continue;
        }
        i += 1;
        switch (inner[i]) {
            'n' => {
                try out.append(mt.t.arena, '\n');
                i += 1;
            },
            'r' => {
                try out.append(mt.t.arena, '\r');
                i += 1;
            },
            't' => {
                try out.append(mt.t.arena, '\t');
                i += 1;
            },
            '\\' => {
                try out.append(mt.t.arena, '\\');
                i += 1;
            },
            '\'' => {
                try out.append(mt.t.arena, '\'');
                i += 1;
            },
            '"' => {
                try out.append(mt.t.arena, '"');
                i += 1;
            },
            'x' => {
                i += 1;
                var val: u8 = 0;
                var digits: u8 = 0;
                while (i < inner.len and digits < 2) : (i += 1) {
                    const d = std.fmt.charToDigit(inner[i], 16) catch break;
                    val = val * 16 + d;
                    digits += 1;
                }
                try out.append(mt.t.arena, val);
            },
            '0'...'7' => {
                var val: u8 = 0;
                var digits: u8 = 0;
                while (i < inner.len and digits < 3 and inner[i] >= '0' and inner[i] <= '7') : (i += 1) {
                    val = val * 8 + (inner[i] - '0');
                    digits += 1;
                }
                try out.append(mt.t.arena, val);
            },
            else => |c| {
                try out.append(mt.t.arena, c);
                i += 1;
            },
        }
    }
    return out.items;
}

fn parseAsmStringConcat(mt: *MacroTranslator) ParseError![]const u8 {
    if (mt.peek() != .string_literal) {
        try mt.fail("unable to translate C expr: expected asm string literal instead got '{s}'", .{mt.peek().symbol()});
        return error.ParseError;
    }
    var buf: std.ArrayList(u8) = .empty;
    while (mt.peek() == .string_literal) {
        const piece = try mt.decodeCStringLit(mt.tokSlice());
        try buf.appendSlice(mt.t.arena, piece);
        mt.i += 1;
    }
    return buf.items;
}

fn isZeroLoopCond(mt: *MacroTranslator) bool {
    const start_i = mt.i;
    var parens: usize = 0;
    while (mt.eat(.l_paren)) parens += 1;
    const is_zero = switch (mt.peek()) {
        .pp_num => blk: {
            const s = mt.tokSlice();
            mt.i += 1;
            const digits = std.mem.trimEnd(u8, s, "uUlL");
            const val = std.fmt.parseInt(u64, digits, 0) catch 1;
            break :blk val == 0;
        },
        .keyword_false => blk: {
            mt.i += 1;
            break :blk true;
        },
        else => false,
    };
    if (!is_zero) {
        mt.i = start_i;
        return false;
    }
    while (parens > 0) : (parens -= 1) {
        if (!mt.eat(.r_paren)) {
            mt.i = start_i;
            return false;
        }
    }
    return true;
}

fn parseCMacroBlock(mt: *MacroTranslator, parent_scope: *Scope, want_value: bool) ParseError!ZigNode {
    var block_scope = try Scope.Block.init(mt.t, parent_scope, want_value);
    defer block_scope.deinit();

    var last_val_expr: ?ZigNode = null;
    while (mt.peek() != .r_brace and mt.peek() != .eof) {
        if (last_val_expr) |prev| {
            const stmt_node = if (isVoidMacroNode(prev))
                prev
            else
                try ZigTag.discard.create(mt.t.arena, .{ .should_skip = false, .value = prev });
            try block_scope.statements.append(mt.t.gpa, stmt_node);
            last_val_expr = null;
        }
        if (want_value and !mt.startsMacroStmt()) {
            const save_i = mt.i;
            if (try mt.parseCTypeName(&block_scope.base)) |_| {
                mt.i = save_i;
                try mt.parseCMacroStmt(&block_scope);
                continue;
            }
            mt.i = save_i;
            const expr = try mt.parseCExprMode(&block_scope.base, true);
            if (mt.peek() == .r_brace) {
                last_val_expr = expr;
                break;
            }
            if (mt.eat(.semicolon)) {
                if (mt.peek() == .r_brace and !isVoidMacroNode(expr)) {
                    last_val_expr = expr;
                    break;
                }
                if (isVoidMacroNode(expr)) {
                    try block_scope.statements.append(mt.t.gpa, expr);
                } else {
                    try block_scope.statements.append(mt.t.gpa, try ZigTag.discard.create(mt.t.arena, .{ .should_skip = false, .value = expr }));
                }
                continue;
            }
            mt.i = save_i;
        }
        try mt.parseCMacroStmt(&block_scope);
    }

    if (want_value) {
        if (last_val_expr) |val_expr| {
            try block_scope.statements.append(mt.t.gpa, try ZigTag.break_val.create(mt.t.arena, .{
                .label = block_scope.label,
                .val = val_expr,
            }));
            return try block_scope.complete();
        }
    }
    block_scope.label = null;
    return try block_scope.complete();
}

fn parseCStmtExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    const blk = try mt.parseCMacroBlock(scope, true);
    try mt.expect(.r_brace);
    try mt.expect(.r_paren);
    return blk;
}

fn parseCMacroStmt(mt: *MacroTranslator, block_scope: *Scope.Block) ParseError!void {
    const arena = mt.t.arena;
    const gpa = mt.t.gpa;
    const scope = &block_scope.base;

    if (mt.eat(.semicolon)) return;

    if (mt.eat(.l_brace)) {
        const blk = try mt.parseCMacroBlock(scope, false);
        try mt.expect(.r_brace);
        if (blk.tag() != .empty_block) try block_scope.statements.append(gpa, blk);
        return;
    }

    if (mt.eat(.keyword_do)) {
        var do_blk = try Scope.Block.init(mt.t, scope, true);
        defer do_blk.deinit();
        const blk_lbl = do_blk.label.?;
        do_blk.label = null;

        const old_lbl = mt.do_while_break_label;
        const old_used = mt.do_while_used_break;
        mt.do_while_break_label = blk_lbl;
        mt.do_while_used_break = false;
        defer {
            mt.do_while_break_label = old_lbl;
            mt.do_while_used_break = old_used;
        }

        if (mt.eat(.l_brace)) {
            while (mt.peek() != .r_brace and mt.peek() != .eof) {
                try mt.parseCMacroStmt(&do_blk);
            }
            try mt.expect(.r_brace);
        } else {
            try mt.parseCMacroStmt(&do_blk);
        }

        try mt.expect(.keyword_while);
        try mt.expect(.l_paren);
        if (!mt.isZeroLoopCond()) {
            try mt.fail("unable to translate C expr: expected do-while(0) terminator", .{});
            return error.ParseError;
        }
        try mt.expect(.r_paren);
        _ = mt.eat(.semicolon);

        if (mt.do_while_used_break) do_blk.label = blk_lbl;
        const do_node = try do_blk.complete();
        if (do_node.tag() != .empty_block) try block_scope.statements.append(gpa, do_node);
        return;
    }

    if (mt.eat(.keyword_break)) {
        const lbl = mt.do_while_break_label orelse {
            try mt.fail("unable to translate C expr: unexpected 'break' outside do-while(0)", .{});
            return error.ParseError;
        };
        mt.do_while_used_break = true;
        try mt.expect(.semicolon);
        try block_scope.statements.append(gpa, try ZigTag.break_label.create(arena, .{ .label = lbl }));
        return;
    }

    if (mt.eat(.keyword_if)) {
        try mt.expect(.l_paren);
        const cond = try mt.macroIntToBool(try mt.parseCExpr(scope));
        try mt.expect(.r_paren);

        var then_blk = try Scope.Block.init(mt.t, scope, false);
        defer then_blk.deinit();
        try mt.parseCMacroStmt(&then_blk);
        const then_node = try then_blk.complete();

        const else_node: ?ZigNode = if (mt.eat(.keyword_else)) blk: {
            var else_blk = try Scope.Block.init(mt.t, scope, false);
            defer else_blk.deinit();
            try mt.parseCMacroStmt(&else_blk);
            break :blk try else_blk.complete();
        } else null;

        try block_scope.statements.append(gpa, try ZigTag.@"if".create(arena, .{
            .cond = cond,
            .then = then_node,
            .@"else" = else_node,
        }));
        return;
    }

    if (mt.eat(.keyword_return)) {
        if (mt.eat(.semicolon)) {
            try block_scope.statements.append(gpa, ZigTag.return_void.init());
        } else {
            const val = try mt.parseCExpr(scope);
            try mt.expect(.semicolon);
            try block_scope.statements.append(gpa, try ZigTag.@"return".create(arena, val));
        }
        return;
    }

    if (isAsmKw(mt.peek())) {
        const asm_node = try mt.parseCAsmStmt(block_scope);
        _ = mt.eat(.semicolon);
        try block_scope.statements.append(gpa, asm_node);
        return;
    }

    // Try local C variable declaration: `<Type> <ident> [= init] [, <ident> [= init]]* ;`
    const save_i = mt.i;
    if (try mt.parseCTypeName(scope)) |base_ty| {
        if (mt.peek() == .identifier or mt.peek() == .extended_identifier) {
            while (true) {
                var ptr_ty = base_ty;
                while (mt.eat(.asterisk)) {
                    ptr_ty = try ZigTag.c_pointer.create(arena, .{
                        .is_const = false,
                        .is_volatile = false,
                        .is_allowzero = false,
                        .elem_type = ptr_ty,
                    });
                }
                if (mt.peek() != .identifier and mt.peek() != .extended_identifier) {
                    try mt.fail("unable to translate C expr: expected identifier instead got '{s}'", .{mt.peek().symbol()});
                    return error.ParseError;
                }
                const var_name = mt.tokSlice();
                mt.i += 1;
                const mangled = try block_scope.makeMangledName(var_name);
                const init_node = if (mt.eat(.equal)) blk: {
                    const raw_init = try mt.parseCAssignExpr(scope, true);
                    break :blk try mt.t.createHelperCallNode(.cast, &.{ ptr_ty, raw_init });
                } else ZigTag.undefined_literal.init();

                try block_scope.statements.append(gpa, try ZigTag.var_decl.create(arena, .{
                    .is_pub = false,
                    .is_const = false,
                    .is_extern = false,
                    .is_export = false,
                    .is_threadlocal = false,
                    .alignment = null,
                    .linksection_string = null,
                    .name = mangled,
                    .type = ptr_ty,
                    .init = init_node,
                }));
                try block_scope.discardVariable(mangled);
                if (!mt.eat(.comma)) break;
            }
            try mt.expect(.semicolon);
            return;
        }
        mt.i = save_i;
    }

    // Expression statement
    const expr = try mt.parseCExprMode(scope, false);
    try mt.expect(.semicolon);
    if (isVoidMacroNode(expr)) {
        try block_scope.statements.append(gpa, expr);
    } else {
        try block_scope.statements.append(gpa, try ZigTag.discard.create(arena, .{ .should_skip = false, .value = expr }));
    }
}

fn parseCAsmStmt(mt: *MacroTranslator, block_scope: *Scope.Block) ParseError!ZigNode {
    const arena = mt.t.arena;
    const gpa = mt.t.gpa;
    const scope = &block_scope.base;

    mt.i += 1; // asm keyword
    var saw_volatile = false;
    while (true) {
        const id = mt.peek();
        if (isVolatileKw(id)) {
            saw_volatile = true;
            mt.i += 1;
        } else if (id == .keyword_inline) {
            mt.i += 1;
        } else if (id == .keyword_goto) {
            try mt.fail("TODO asm goto in macro", .{});
            return error.ParseError;
        } else break;
    }
    try mt.expect(.l_paren);
    const raw_template = try mt.parseAsmStringConcat();

    if (mt.eat(.r_paren)) {
        const rewritten = try Translator.rewriteGccAsmTemplate(arena, raw_template, &.{}, false);
        const quoted = try std.fmt.allocPrint(arena, "\"{f}\"", .{std.zig.fmtString(rewritten)});
        const tpl_node = try ZigTag.string_literal.create(arena, quoted);
        return ZigTag.asm_full.create(arena, .{
            .is_volatile = true,
            .asm_str = tpl_node,
            .outputs = &.{},
            .inputs = &.{},
            .clobbers = &.{},
        });
    }

    const ParsedOp = struct {
        sym: []const u8,
        constraint: []const u8,
        expr: ZigNode,
    };

    var out_ops: std.ArrayList(ParsedOp) = .empty;
    defer out_ops.deinit(gpa);
    var in_ops: std.ArrayList(ParsedOp) = .empty;
    defer in_ops.deinit(gpa);
    var clobbers: std.ArrayList([]const u8) = .empty;
    defer clobbers.deinit(gpa);
    var op_names: std.ArrayList([]const u8) = .empty;
    defer op_names.deinit(gpa);

    var pending_colons: u8 = 0;
    const ColonHelper = struct {
        fn eat(m: *MacroTranslator, pending: *u8) bool {
            if (pending.* > 0) {
                pending.* -= 1;
                return true;
            }
            if (m.eat(.colon)) return true;
            if (m.eat(.colon_colon)) {
                pending.* += 1;
                return true;
            }
            return false;
        }
        fn atEnd(m: *const MacroTranslator, pending: u8) bool {
            if (pending > 0) return true;
            return switch (m.peek()) {
                .colon, .colon_colon, .r_paren => true,
                else => false,
            };
        }
        fn parseOp(
            m: *MacroTranslator,
            sc: *Scope,
            ops: *std.ArrayList(ParsedOp),
            names: *std.ArrayList([]const u8),
        ) ParseError!void {
            while (true) {
                const sym = if (m.eat(.l_bracket)) blk: {
                    if (m.peek() != .identifier and m.peek() != .extended_identifier) {
                        try m.fail("expected asm operand name", .{});
                        return error.ParseError;
                    }
                    const s = m.tokSlice();
                    m.i += 1;
                    try m.expect(.r_bracket);
                    break :blk s;
                } else try std.fmt.allocPrint(m.t.arena, "__op{d}", .{names.items.len});
                const constraint = try m.parseAsmStringConcat();
                try m.expect(.l_paren);
                const expr = try m.parseCExpr(sc);
                try m.expect(.r_paren);
                try names.append(m.t.gpa, sym);
                try ops.append(m.t.gpa, .{ .sym = sym, .constraint = constraint, .expr = expr });
                if (!m.eat(.comma)) break;
            }
        }
    };

    if (!ColonHelper.eat(mt, &pending_colons)) {
        try mt.fail("unable to translate C expr: expected ':' instead got '{s}'", .{mt.peek().symbol()});
        return error.ParseError;
    }
    // Outputs
    if (!ColonHelper.atEnd(mt, pending_colons)) {
        try ColonHelper.parseOp(mt, scope, &out_ops, &op_names);
    }

    // Inputs
    if (ColonHelper.eat(mt, &pending_colons)) {
        if (!ColonHelper.atEnd(mt, pending_colons)) {
            try ColonHelper.parseOp(mt, scope, &in_ops, &op_names);
        }
        // Clobbers
        if (ColonHelper.eat(mt, &pending_colons)) {
            if (!ColonHelper.atEnd(mt, pending_colons)) {
                while (true) {
                    const raw_clob = try mt.parseAsmStringConcat();
                    const clean_clob = mt.t.normalizeAsmClobber(raw_clob) orelse {
                        if (!mt.eat(.comma)) break;
                        continue;
                    };
                    var dup = false;
                    for (clobbers.items) |existing| {
                        if (std.mem.eql(u8, existing, clean_clob)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try clobbers.append(gpa, clean_clob);
                    if (!mt.eat(.comma)) break;
                }
            }
        }
    }
    if (pending_colons != 0) {
        try mt.fail("unable to translate C expr: unexpected ':' in asm", .{});
        return error.ParseError;
    }
    try mt.expect(.r_paren);

    const rewritten = try Translator.rewriteGccAsmTemplate(arena, raw_template, op_names.items, true);
    const quoted = try std.fmt.allocPrint(arena, "\"{f}\"", .{std.zig.fmtString(rewritten)});
    const tpl_node = try ZigTag.string_literal.create(arena, quoted);

    if (out_ops.items.len == 0) {
        const inputs_out = try arena.alloc(ast.Payload.AsmInput, in_ops.items.len);
        for (in_ops.items, 0..) |inp, idx| {
            inputs_out[idx] = .{ .asm_symbolic_name = inp.sym, .constraint = inp.constraint, .expr = inp.expr };
        }
        return ZigTag.asm_full.create(arena, .{
            .is_volatile = saw_volatile or in_ops.items.len > 0 or clobbers.items.len > 0,
            .asm_str = tpl_node,
            .outputs = &.{},
            .inputs = inputs_out,
            .clobbers = try arena.dupe([]const u8, clobbers.items),
        });
    }

    var wrap_blk = try Scope.Block.init(mt.t, scope, false);
    defer wrap_blk.deinit();

    var outputs_out: std.ArrayList(ast.Payload.AsmOutput) = .empty;
    defer outputs_out.deinit(gpa);
    var inputs_out: std.ArrayList(ast.Payload.AsmInput) = .empty;
    defer inputs_out.deinit(gpa);
    var writebacks: std.ArrayList(ZigNode) = .empty;
    defer writebacks.deinit(gpa);

    for (out_ops.items, 0..) |out, idx| {
        if (!isValidMacroLvalue(out.expr)) {
            try mt.fail("unable to translate C expr: invalid assignment target", .{});
            return error.ParseError;
        }
        const raw_c = std.mem.trim(u8, out.constraint, " \t");
        if (raw_c.len == 0 or (raw_c[0] != '=' and raw_c[0] != '+')) {
            try mt.fail("unsupported asm output constraint '{s}'", .{raw_c});
            return error.ParseError;
        }
        const is_rw = raw_c[0] == '+';
        const out_c = if (is_rw) try std.fmt.allocPrint(arena, "={s}", .{raw_c[1..]}) else raw_c;
        const tmp_name = try wrap_blk.reserveMangledName("asm_out");
        const out_ty = try ZigTag.typeof.create(arena, out.expr);
        const init_node = if (is_rw) out.expr else ZigTag.undefined_literal.init();
        try wrap_blk.statements.append(gpa, try ZigTag.var_decl.create(arena, .{
            .is_pub = false,
            .is_const = false,
            .is_extern = false,
            .is_export = false,
            .is_threadlocal = false,
            .alignment = null,
            .linksection_string = null,
            .name = tmp_name,
            .type = out_ty,
            .init = init_node,
        }));
        const tmp_ident = try ZigTag.identifier.create(arena, tmp_name);
        try outputs_out.append(gpa, .{
            .asm_symbolic_name = out.sym,
            .constraint = out_c,
            .variable_name = tmp_name,
        });
        if (is_rw) {
            try inputs_out.append(gpa, .{
                .asm_symbolic_name = try std.fmt.allocPrint(arena, "__tie{d}", .{idx}),
                .constraint = try std.fmt.allocPrint(arena, "{d}", .{idx}),
                .expr = tmp_ident,
            });
        }
        try writebacks.append(gpa, try ZigTag.assign.create(arena, .{ .lhs = out.expr, .rhs = tmp_ident }));
    }

    for (in_ops.items) |inp| {
        try inputs_out.append(gpa, .{
            .asm_symbolic_name = inp.sym,
            .constraint = inp.constraint,
            .expr = inp.expr,
        });
    }

    try wrap_blk.statements.append(gpa, try ZigTag.asm_full.create(arena, .{
        .is_volatile = saw_volatile or out_ops.items.len > 0,
        .asm_str = tpl_node,
        .outputs = try arena.dupe(ast.Payload.AsmOutput, outputs_out.items),
        .inputs = try arena.dupe(ast.Payload.AsmInput, inputs_out.items),
        .clobbers = try arena.dupe([]const u8, clobbers.items),
    }));
    for (writebacks.items) |wb| try wrap_blk.statements.append(gpa, wb);
    return try wrap_blk.complete();
}

fn parseCUnaryExpr(mt: *MacroTranslator, scope: *Scope) ParseError!ZigNode {
    switch (mt.peek()) {
        .bang => {
            mt.i += 1;
            const operand = try mt.macroIntToBool(try mt.parseCCastExpr(scope));
            return ZigTag.not.create(mt.t.arena, operand);
        },
        .minus => {
            mt.i += 1;
            const operand = try mt.macroIntFromBool(try mt.parseCCastExpr(scope));
            return ZigTag.negate.create(mt.t.arena, operand);
        },
        .plus => {
            mt.i += 1;
            return try mt.parseCCastExpr(scope);
        },
        .tilde => {
            mt.i += 1;
            const operand = try mt.macroIntFromBool(try mt.parseCCastExpr(scope));
            return ZigTag.bit_not.create(mt.t.arena, operand);
        },
        .asterisk => {
            mt.i += 1;
            const operand = try mt.parseCCastExpr(scope);
            return ZigTag.deref.create(mt.t.arena, operand);
        },
        .ampersand => {
            mt.i += 1;
            const operand = try mt.parseCCastExpr(scope);
            return ZigTag.address_of.create(mt.t.arena, operand);
        },
        .keyword_sizeof => {
            mt.i += 1;
            const operand = if (mt.eat(.l_paren)) blk: {
                const inner = (try mt.parseCTypeName(scope)) orelse try mt.parseCUnaryExpr(scope);
                try mt.expect(.r_paren);
                break :blk inner;
            } else try mt.parseCUnaryExpr(scope);

            return mt.t.createHelperCallNode(.sizeof, &.{operand});
        },
        .keyword_alignof => {
            mt.i += 1;
            // TODO this won't work if using <stdalign.h>'s
            // #define alignof _Alignof
            try mt.expect(.l_paren);
            const operand = (try mt.parseCTypeName(scope)) orelse try mt.parseCUnaryExpr(scope);
            try mt.expect(.r_paren);

            return ZigTag.alignof.create(mt.t.arena, operand);
        },
        .plus_plus, .minus_minus => {
            const op_id = mt.peek();
            mt.i += 1;
            const operand = try mt.parseCUnaryExpr(scope);
            return mt.buildIncDec(scope, operand, op_id, true);
        },
        else => {},
    }

    return try mt.parseCPostfixExpr(scope, null);
}
