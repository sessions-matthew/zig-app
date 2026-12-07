const std = @import("std");

pub const ContextMode = enum {
    ambient,
    explicit,
};

pub const OomMode = enum {
    panic,
    @"error",
};

pub const MemBackend = enum {
    gc,
    mimalloc,
    std,
};

pub const UnicodeBackend = enum {
    utf8proc,
    zig,
};

pub const RegexBackend = enum {
    pcre2,
    zig,
};

pub const FeatureConfig = struct {
    context_mode: ContextMode = .ambient,
    oom_mode: OomMode = .panic,
    mem_backend: MemBackend = .gc,
    unicode_backend: UnicodeBackend = .utf8proc,
    regex_backend: RegexBackend = .pcre2,
    enable_strings: bool = true,
    enable_regex: bool = true,
    enable_collections: bool = true,
    enable_dod: bool = true,
    enable_sync: bool = true,
    enable_coro: bool = true,
    enable_errors: bool = true,
    enable_time: bool = true,
    enable_json: bool = true,
    enable_fs: bool = true,
    enable_cli: bool = true,
    enable_http: bool = true,
};

const CLibs = struct {
    bdwgc: ?*std.Build.Step.Compile = null,
    mimalloc: ?*std.Build.Step.Compile = null,
    utf8proc: ?*std.Build.Step.Compile = null,
    pcre2: ?*std.Build.Step.Compile = null,
};

const pcre2_sources: []const []const u8 = &.{
    "pcre2-10.47/src/pcre2_auto_possess.c",
    "pcre2-10.47/src/pcre2_chkdint.c",
    "pcre2-10.47/src/pcre2_compile.c",
    "pcre2-10.47/src/pcre2_compile_cgroup.c",
    "pcre2-10.47/src/pcre2_compile_class.c",
    "pcre2-10.47/src/pcre2_config.c",
    "pcre2-10.47/src/pcre2_context.c",
    "pcre2-10.47/src/pcre2_convert.c",
    "pcre2-10.47/src/pcre2_dfa_match.c",
    "pcre2-10.47/src/pcre2_error.c",
    "pcre2-10.47/src/pcre2_extuni.c",
    "pcre2-10.47/src/pcre2_find_bracket.c",
    "pcre2-10.47/src/pcre2_jit_compile.c",
    "pcre2-10.47/src/pcre2_maketables.c",
    "pcre2-10.47/src/pcre2_match.c",
    "pcre2-10.47/src/pcre2_match_data.c",
    "pcre2-10.47/src/pcre2_match_next.c",
    "pcre2-10.47/src/pcre2_newline.c",
    "pcre2-10.47/src/pcre2_ord2utf.c",
    "pcre2-10.47/src/pcre2_pattern_info.c",
    "pcre2-10.47/src/pcre2_script_run.c",
    "pcre2-10.47/src/pcre2_serialize.c",
    "pcre2-10.47/src/pcre2_string_utils.c",
    "pcre2-10.47/src/pcre2_study.c",
    "pcre2-10.47/src/pcre2_substitute.c",
    "pcre2-10.47/src/pcre2_substring.c",
    "pcre2-10.47/src/pcre2_tables.c",
    "pcre2-10.47/src/pcre2_ucd.c",
    "pcre2-10.47/src/pcre2_valid_utf.c",
    "pcre2-10.47/src/pcre2_xclass.c",
};

fn buildBdwgcLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) ?*std.Build.Step.Compile {
    const dep = b.lazyDependency("bdwgc", .{}) orelse return null;
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(dep.path("gc-8.2.12/include"));
    const flags = [_][]const u8{
        "-DGC_THREADS",
        "-DGC_BUILTIN_ATOMIC",
        "-DALL_INTERIOR_POINTERS",
        "-DNO_EXECUTE_PERMISSION",
        "-DENABLE_DISCLAIM",
        "-DJAVA_FINALIZATION",
        "-fno-sanitize=undefined",
    };
    mod.addCSourceFile(.{
        .file = dep.path("gc-8.2.12/extra/gc.c"),
        // AppKit/Metal exceeds the default 2048 Mach-O root ranges. Collection
        // must also be able to push that larger root table onto its mark stack.
        .flags = if (target.result.os.tag == .macos) &(flags ++ .{
            "-DLARGE_CONFIG", // 8192 root ranges.
            "-DINITIAL_MARK_STACK_SIZE=16384",
        }) else &flags,
    });
    return b.addLibrary(.{
        .name = "gc",
        .linkage = .static,
        .root_module = mod,
    });
}

fn buildMimallocLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) ?*std.Build.Step.Compile {
    const dep = b.lazyDependency("mimalloc", .{}) orelse return null;
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(dep.path("mimalloc-2.1.9/include"));
    mod.addCSourceFile(.{
        .file = dep.path("mimalloc-2.1.9/src/static.c"),
        .flags = &.{
            "-DMI_STATIC_LIB",
            "-fno-sanitize=undefined",
        },
    });
    return b.addLibrary(.{
        .name = "mimalloc",
        .linkage = .static,
        .root_module = mod,
    });
}

fn buildUtf8procLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) ?*std.Build.Step.Compile {
    const dep = b.lazyDependency("utf8proc", .{}) orelse return null;
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(dep.path("utf8proc-2.12.0"));
    mod.addCSourceFile(.{
        .file = dep.path("utf8proc-2.12.0/utf8proc.c"),
        .flags = &.{
            "-DUTF8PROC_STATIC",
            "-fno-sanitize=undefined",
        },
    });
    return b.addLibrary(.{
        .name = "utf8proc",
        .linkage = .static,
        .root_module = mod,
    });
}

fn buildPcre2Lib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) ?*std.Build.Step.Compile {
    const dep = b.lazyDependency("pcre2", .{}) orelse return null;
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(dep.path("pcre2-10.47/src/pcre2.h.generic"), "pcre2.h");
    _ = wf.addCopyFile(dep.path("pcre2-10.47/src/config.h.generic"), "config.h");
    const chartables = wf.addCopyFile(dep.path("pcre2-10.47/src/pcre2_chartables.c.dist"), "pcre2_chartables.c");

    const flags: []const []const u8 = &.{
        "-std=c99",
        "-DHAVE_CONFIG_H=1",
        "-DPCRE2_CODE_UNIT_WIDTH=8",
        "-DPCRE2_STATIC=1",
        "-DSUPPORT_PCRE2_8=1",
        "-DSUPPORT_UNICODE=1",
        "-DHAVE_STDLIB_H=1",
        "-DHAVE_STRING_H=1",
        "-DHAVE_MEMMOVE=1",
        "-fno-sanitize=undefined",
    };

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(wf.getDirectory());
    mod.addIncludePath(dep.path("pcre2-10.47/src"));
    mod.addCSourceFiles(.{
        .root = dep.path("."),
        .files = pcre2_sources,
        .flags = flags,
    });
    mod.addCSourceFile(.{
        .file = chartables,
        .flags = flags,
    });

    return b.addLibrary(.{
        .name = "pcre2-8",
        .linkage = .static,
        .root_module = mod,
    });
}

fn resolveCLibs(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    cfg: FeatureConfig,
) CLibs {
    return .{
        .bdwgc = if (cfg.mem_backend == .gc) buildBdwgcLib(b, target, optimize) else null,
        .mimalloc = if (cfg.mem_backend == .mimalloc) buildMimallocLib(b, target, optimize) else null,
        .utf8proc = if (cfg.enable_strings and cfg.unicode_backend == .utf8proc) buildUtf8procLib(b, target, optimize) else null,
        .pcre2 = if (cfg.enable_regex and cfg.regex_backend == .pcre2) buildPcre2Lib(b, target, optimize) else null,
    };
}

const ModuleSet = struct {
    config: *std.Build.Module,
    contracts: *std.Build.Module,
    mem_backends: *std.Build.Module,
    runtime: *std.Build.Module,
    mem: *std.Build.Module,
    func: *std.Build.Module,
    str: ?*std.Build.Module,
    regex: ?*std.Build.Module,
    collections: ?*std.Build.Module,
    dod: ?*std.Build.Module,
    sync: ?*std.Build.Module,
    coro: ?*std.Build.Module,
    errors: ?*std.Build.Module,
    time: ?*std.Build.Module,
    json: ?*std.Build.Module,
    fs: ?*std.Build.Module,
    cli: ?*std.Build.Module,
    http: ?*std.Build.Module,
    root: *std.Build.Module,
};

fn buildModuleSet(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    cfg: FeatureConfig,
    export_public: bool,
) ModuleSet {
    const opts = b.addOptions();
    opts.addOption(ContextMode, "context_mode", cfg.context_mode);
    opts.addOption(OomMode, "oom_mode", cfg.oom_mode);
    opts.addOption(MemBackend, "mem_backend", cfg.mem_backend);
    opts.addOption(UnicodeBackend, "unicode_backend", cfg.unicode_backend);
    opts.addOption(RegexBackend, "regex_backend", cfg.regex_backend);
    opts.addOption(bool, "enable_strings", cfg.enable_strings);
    opts.addOption(bool, "enable_regex", cfg.enable_regex);
    opts.addOption(bool, "enable_collections", cfg.enable_collections);
    opts.addOption(bool, "enable_dod", cfg.enable_dod);
    opts.addOption(bool, "enable_sync", cfg.enable_sync);
    opts.addOption(bool, "enable_coro", cfg.enable_coro);
    opts.addOption(bool, "enable_errors", cfg.enable_errors);
    opts.addOption(bool, "enable_time", cfg.enable_time);
    opts.addOption(bool, "enable_json", cfg.enable_json);
    opts.addOption(bool, "enable_fs", cfg.enable_fs);
    opts.addOption(bool, "enable_cli", cfg.enable_cli);
    opts.addOption(bool, "enable_http", cfg.enable_http);

    const clibs = resolveCLibs(b, target, optimize, cfg);

    const makeMod = struct {
        fn call(
            builder: *std.Build,
            pub_name: ?[]const u8,
            opts_step: *std.Build.Step.Options,
            source_path: []const u8,
            tgt: std.Build.ResolvedTarget,
            opt: std.builtin.OptimizeMode,
            imports: []const std.Build.Module.Import,
        ) *std.Build.Module {
            const m = if (pub_name) |name|
                builder.addModule(name, .{
                    .root_source_file = builder.path(source_path),
                    .target = tgt,
                    .optimize = opt,
                    .imports = imports,
                })
            else
                builder.createModule(.{
                    .root_source_file = builder.path(source_path),
                    .target = tgt,
                    .optimize = opt,
                    .imports = imports,
                });
            m.addOptions("build_options", opts_step);
            return m;
        }
    }.call;

    const config_mod = makeMod(
        b,
        if (export_public) "config" else null,
        opts,
        "src/config/root.zig",
        target,
        optimize,
        &.{},
    );

    const contracts_mod = makeMod(
        b,
        null,
        opts,
        "src/mem/contracts.zig",
        target,
        optimize,
        &.{},
    );

    const mem_backends_mod = makeMod(
        b,
        null,
        opts,
        "src/mem/backends/root.zig",
        target,
        optimize,
        &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "contracts", .module = contracts_mod },
        },
    );
    if (clibs.bdwgc) |lib| {
        mem_backends_mod.linkLibrary(lib);
        mem_backends_mod.link_libc = true;
    }
    if (clibs.mimalloc) |lib| {
        mem_backends_mod.linkLibrary(lib);
        mem_backends_mod.link_libc = true;
    }

    const runtime_mod = makeMod(
        b,
        if (export_public) "runtime" else null,
        opts,
        "src/runtime/root.zig",
        target,
        optimize,
        &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "mem_backends", .module = mem_backends_mod },
        },
    );

    const mem_mod = makeMod(
        b,
        if (export_public) "mem" else null,
        opts,
        "src/mem/root.zig",
        target,
        optimize,
        &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "contracts", .module = contracts_mod },
            .{ .name = "mem_backends", .module = mem_backends_mod },
            .{ .name = "runtime", .module = runtime_mod },
        },
    );

    const func_mod = makeMod(
        b,
        if (export_public) "func" else null,
        opts,
        "src/func/root.zig",
        target,
        optimize,
        &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "mem", .module = mem_mod },
        },
    );

    const str_mod: ?*std.Build.Module = if (cfg.enable_strings) blk: {
        const m = makeMod(
            b,
            if (export_public) "str" else null,
            opts,
            "src/str/root.zig",
            target,
            optimize,
            &.{
                .{ .name = "config", .module = config_mod },
                .{ .name = "runtime", .module = runtime_mod },
                .{ .name = "mem", .module = mem_mod },
            },
        );
        if (clibs.utf8proc) |lib| {
            m.linkLibrary(lib);
            m.link_libc = true;
        }
        break :blk m;
    } else null;

    const regex_mod: ?*std.Build.Module = if (cfg.enable_regex and cfg.enable_strings) blk: {
        const m = makeMod(
            b,
            if (export_public) "regex" else null,
            opts,
            "src/regex/root.zig",
            target,
            optimize,
            &.{
                .{ .name = "config", .module = config_mod },
                .{ .name = "runtime", .module = runtime_mod },
                .{ .name = "mem", .module = mem_mod },
                .{ .name = "str", .module = str_mod.? },
            },
        );
        if (clibs.pcre2) |lib| {
            m.linkLibrary(lib);
            m.link_libc = true;
        }
        break :blk m;
    } else null;

    const collections_mod: ?*std.Build.Module = if (cfg.enable_collections) blk: {
        var col_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer col_imports.deinit(b.allocator);
        col_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "mem", .module = mem_mod },
            .{ .name = "func", .module = func_mod },
        }) catch @panic("OOM");
        if (str_mod) |sm| {
            col_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        }
        break :blk makeMod(
            b,
            if (export_public) "collections" else null,
            opts,
            "src/collections/root.zig",
            target,
            optimize,
            col_imports.items,
        );
    } else null;

    const dod_mod: ?*std.Build.Module = if (cfg.enable_dod and cfg.enable_collections) blk: {
        var dod_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer dod_imports.deinit(b.allocator);
        dod_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "mem", .module = mem_mod },
            .{ .name = "collections", .module = collections_mod.? },
        }) catch @panic("OOM");
        if (str_mod) |sm| {
            dod_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        }
        break :blk makeMod(
            b,
            if (export_public) "dod" else null,
            opts,
            "src/dod/root.zig",
            target,
            optimize,
            dod_imports.items,
        );
    } else null;

    const coro_mod: ?*std.Build.Module = if (cfg.enable_coro) blk: {
        var coro_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer coro_imports.deinit(b.allocator);
        coro_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "mem", .module = mem_mod },
        }) catch @panic("OOM");
        if (collections_mod) |cm| {
            coro_imports.append(b.allocator, .{ .name = "collections", .module = cm }) catch @panic("OOM");
        }
        break :blk makeMod(
            b,
            if (export_public) "coro" else null,
            opts,
            "src/coro/root.zig",
            target,
            optimize,
            coro_imports.items,
        );
    } else null;

    const sync_mod: ?*std.Build.Module = if (cfg.enable_sync) blk: {
        var sync_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer sync_imports.deinit(b.allocator);
        sync_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "mem", .module = mem_mod },
            .{ .name = "func", .module = func_mod },
        }) catch @panic("OOM");
        if (str_mod) |sm| {
            sync_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        }
        if (coro_mod) |cm| {
            sync_imports.append(b.allocator, .{ .name = "coro", .module = cm }) catch @panic("OOM");
        }
        break :blk makeMod(
            b,
            if (export_public) "sync" else null,
            opts,
            "src/sync/root.zig",
            target,
            optimize,
            sync_imports.items,
        );
    } else null;

    const errors_mod: ?*std.Build.Module = if (cfg.enable_errors) blk: {
        var errors_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer errors_imports.deinit(b.allocator);
        errors_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
        }) catch @panic("OOM");
        if (str_mod) |sm| errors_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        break :blk makeMod(
            b,
            if (export_public) "errors" else null,
            opts,
            "src/errors/root.zig",
            target,
            optimize,
            errors_imports.items,
        );
    } else null;

    const time_mod: ?*std.Build.Module = if (cfg.enable_time) blk: {
        var time_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer time_imports.deinit(b.allocator);
        time_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
        }) catch @panic("OOM");
        if (str_mod) |sm| time_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        break :blk makeMod(
            b,
            if (export_public) "time" else null,
            opts,
            "src/time/root.zig",
            target,
            optimize,
            time_imports.items,
        );
    } else null;

    const json_mod: ?*std.Build.Module = if (cfg.enable_json) blk: {
        var json_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer json_imports.deinit(b.allocator);
        json_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "mem", .module = mem_mod },
        }) catch @panic("OOM");
        if (str_mod) |sm| json_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        if (collections_mod) |cm| json_imports.append(b.allocator, .{ .name = "collections", .module = cm }) catch @panic("OOM");
        if (dod_mod) |dm| json_imports.append(b.allocator, .{ .name = "dod", .module = dm }) catch @panic("OOM");
        if (errors_mod) |em| json_imports.append(b.allocator, .{ .name = "errors", .module = em }) catch @panic("OOM");
        break :blk makeMod(
            b,
            if (export_public) "json" else null,
            opts,
            "src/json/root.zig",
            target,
            optimize,
            json_imports.items,
        );
    } else null;

    const fs_mod: ?*std.Build.Module = if (cfg.enable_fs) blk: {
        var fs_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer fs_imports.deinit(b.allocator);
        fs_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
        }) catch @panic("OOM");
        if (errors_mod) |em| fs_imports.append(b.allocator, .{ .name = "errors", .module = em }) catch @panic("OOM");
        if (str_mod) |sm| fs_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        if (collections_mod) |cm| fs_imports.append(b.allocator, .{ .name = "collections", .module = cm }) catch @panic("OOM");
        break :blk makeMod(
            b,
            if (export_public) "fs" else null,
            opts,
            "src/fs/root.zig",
            target,
            optimize,
            fs_imports.items,
        );
    } else null;

    const cli_mod: ?*std.Build.Module = if (cfg.enable_cli) blk: {
        var cli_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer cli_imports.deinit(b.allocator);
        cli_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
        }) catch @panic("OOM");
        if (errors_mod) |em| cli_imports.append(b.allocator, .{ .name = "errors", .module = em }) catch @panic("OOM");
        if (str_mod) |sm| cli_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        if (collections_mod) |cm| cli_imports.append(b.allocator, .{ .name = "collections", .module = cm }) catch @panic("OOM");
        break :blk makeMod(
            b,
            if (export_public) "cli" else null,
            opts,
            "src/cli/root.zig",
            target,
            optimize,
            cli_imports.items,
        );
    } else null;

    const http_mod: ?*std.Build.Module = if (cfg.enable_http) blk: {
        var http_imports: std.ArrayList(std.Build.Module.Import) = .empty;
        defer http_imports.deinit(b.allocator);
        http_imports.appendSlice(b.allocator, &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "mem", .module = mem_mod },
            .{ .name = "func", .module = func_mod },
        }) catch @panic("OOM");
        if (errors_mod) |em| http_imports.append(b.allocator, .{ .name = "errors", .module = em }) catch @panic("OOM");
        if (str_mod) |sm| http_imports.append(b.allocator, .{ .name = "str", .module = sm }) catch @panic("OOM");
        if (collections_mod) |cm| http_imports.append(b.allocator, .{ .name = "collections", .module = cm }) catch @panic("OOM");
        if (json_mod) |jm| http_imports.append(b.allocator, .{ .name = "json", .module = jm }) catch @panic("OOM");
        break :blk makeMod(
            b,
            if (export_public) "http" else null,
            opts,
            "src/http/root.zig",
            target,
            optimize,
            http_imports.items,
        );
    } else null;

    var root_imports_list: std.ArrayList(std.Build.Module.Import) = .empty;
    defer root_imports_list.deinit(b.allocator);
    root_imports_list.appendSlice(b.allocator, &.{
        .{ .name = "config", .module = config_mod },
        .{ .name = "runtime", .module = runtime_mod },
        .{ .name = "mem", .module = mem_mod },
        .{ .name = "func", .module = func_mod },
    }) catch @panic("OOM");
    if (str_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "str", .module = m }) catch @panic("OOM");
    }
    if (regex_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "regex", .module = m }) catch @panic("OOM");
    }
    if (collections_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "collections", .module = m }) catch @panic("OOM");
    }
    if (dod_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "dod", .module = m }) catch @panic("OOM");
    }
    if (sync_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "sync", .module = m }) catch @panic("OOM");
    }
    if (coro_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "coro", .module = m }) catch @panic("OOM");
    }
    if (errors_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "errors", .module = m }) catch @panic("OOM");
    }
    if (time_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "time", .module = m }) catch @panic("OOM");
    }
    if (json_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "json", .module = m }) catch @panic("OOM");
    }
    if (fs_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "fs", .module = m }) catch @panic("OOM");
    }
    if (cli_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "cli", .module = m }) catch @panic("OOM");
    }
    if (http_mod) |m| {
        root_imports_list.append(b.allocator, .{ .name = "http", .module = m }) catch @panic("OOM");
    }
    const root_imports = root_imports_list.items;

    const root_mod = makeMod(
        b,
        if (export_public) "zhigh" else null,
        opts,
        "src/root.zig",
        target,
        optimize,
        root_imports,
    );

    if (export_public) {
        inline for (.{ "zig_high", "zigh" }) |alias_name| {
            const alias_mod = b.addModule(alias_name, .{
                .root_source_file = b.path("src/root.zig"),
                .target = target,
                .optimize = optimize,
                .imports = root_imports,
            });
            alias_mod.addOptions("build_options", opts);
        }
    }

    return .{
        .config = config_mod,
        .contracts = contracts_mod,
        .mem_backends = mem_backends_mod,
        .runtime = runtime_mod,
        .mem = mem_mod,
        .func = func_mod,
        .str = str_mod,
        .regex = regex_mod,
        .collections = collections_mod,
        .dod = dod_mod,
        .sync = sync_mod,
        .coro = coro_mod,
        .errors = errors_mod,
        .time = time_mod,
        .json = json_mod,
        .fs = fs_mod,
        .cli = cli_mod,
        .http = http_mod,
        .root = root_mod,
    };
}

fn addModuleTests(b: *std.Build, step: *std.Build.Step, mods: ModuleSet) void {
    const test_modules = [_]?*std.Build.Module{
        mods.contracts,
        mods.mem_backends,
        mods.runtime,
        mods.mem,
        mods.func,
        mods.str,
        mods.regex,
        mods.collections,
        mods.dod,
        mods.sync,
        mods.coro,
        mods.errors,
        mods.time,
        mods.json,
        mods.fs,
        mods.cli,
        mods.http,
        mods.root,
    };
    for (test_modules) |maybe_m| {
        const m = maybe_m orelse continue;
        const t = b.addTest(.{ .root_module = m });
        const run_t = b.addRunArtifact(t);
        step.dependOn(&run_t.step);
    }
}

fn buildCoreModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption(ContextMode, "context_mode", .explicit);
    opts.addOption(OomMode, "oom_mode", .@"error");
    opts.addOption(MemBackend, "mem_backend", .std);
    opts.addOption(UnicodeBackend, "unicode_backend", .zig);
    opts.addOption(RegexBackend, "regex_backend", .zig);
    opts.addOption(bool, "enable_strings", false);
    opts.addOption(bool, "enable_regex", false);
    opts.addOption(bool, "enable_collections", true);
    opts.addOption(bool, "enable_dod", true);
    opts.addOption(bool, "enable_sync", false);
    opts.addOption(bool, "enable_coro", true);
    opts.addOption(bool, "enable_errors", false);
    opts.addOption(bool, "enable_time", false);
    opts.addOption(bool, "enable_json", false);
    opts.addOption(bool, "enable_fs", false);
    opts.addOption(bool, "enable_cli", false);
    opts.addOption(bool, "enable_http", false);
    opts.addOption(bool, "has_compiler_extensions", false);

    const core_config_mod = b.createModule(.{
        .root_source_file = b.path("src/config/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    core_config_mod.addOptions("build_options", opts);

    const core_func_mod = b.createModule(.{
        .root_source_file = b.path("src/func/core_root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const core_col_mod = b.createModule(.{
        .root_source_file = b.path("src/collections/core_root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "config", .module = core_config_mod },
            .{ .name = "func", .module = core_func_mod },
        },
    });

    const core_coro_mod = b.createModule(.{
        .root_source_file = b.path("src/coro/generator.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "config", .module = core_config_mod },
            .{ .name = "collections", .module = core_col_mod },
        },
    });

    const core_dod_mod = b.createModule(.{
        .root_source_file = b.path("src/dod/ordered_ring.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "collections", .module = core_col_mod },
        },
    });

    const core_scan_mod = b.createModule(.{
        .root_source_file = b.path("src/str/scan.zig"),
        .target = target,
        .optimize = optimize,
    });

    return b.addModule("core", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "config", .module = core_config_mod },
            .{ .name = "func", .module = core_func_mod },
            .{ .name = "collections", .module = core_col_mod },
            .{ .name = "coro", .module = core_coro_mod },
            .{ .name = "dod", .module = core_dod_mod },
            .{ .name = "scan", .module = core_scan_mod },
        },
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core_only = b.option(bool, "core_only", "Only expose the freestanding zero-alloc `core` module") orelse false;
    const core_mod = buildCoreModule(b, target, optimize);
    if (core_only or target.result.os.tag == .freestanding) {
        return;
    }

    const context_opt = b.option(ContextMode, "context", "Enforced API context mode: ambient (default) or explicit") orelse .ambient;
    const oom_opt = b.option(OomMode, "oom", "Out-of-memory behavior: panic (default in ambient) or error (default in explicit)");
    const gc_opt = b.option(bool, "gc", "Convenience toggle: true selects -Dmem=gc, false selects -Dmem=mimalloc (unless -Dmem is set)");
    const mem_opt = b.option(MemBackend, "mem", "Memory backend: gc (default), mimalloc, or std");
    const unicode_opt = b.option(UnicodeBackend, "unicode", "Unicode backend: utf8proc (default) or zig") orelse .utf8proc;
    const regex_opt = b.option(RegexBackend, "regex", "Regex backend: pcre2 (default) or zig") orelse .pcre2;

    const enable_strings = b.option(bool, "strings", "Enable rich String & Unicode module (default: true)") orelse true;
    const enable_regex = b.option(bool, "enable_regex", "Enable Regex module (default: true)") orelse true;
    const enable_collections = b.option(bool, "collections", "Enable List/Map/Set/Sequence module (default: true)") orelse true;
    const enable_dod = b.option(bool, "dod", "Enable Data-Oriented Design Table/Pool/InternPool module (default: true)") orelse true;
    const enable_sync = b.option(bool, "sync", "Enable Go/Kotlin concurrency module (default: true)") orelse true;
    const enable_coro = b.option(bool, "coro", "Enable stackless coroutines and cooperative scheduler module (default: true)") orelse true;
    const enable_errors = b.option(bool, "errors", "Enable thread-local rich error diagnostics module (default: true)") orelse true;
    const enable_time = b.option(bool, "time", "Enable Duration/Stopwatch/DateTime module (default: true)") orelse true;
    const enable_json = b.option(bool, "json", "Enable native JSON serialization and JsonValue module (default: true)") orelse true;
    const enable_fs = b.option(bool, "fs", "Enable ergonomic fs/path/proc module (default: true)") orelse true;
    const enable_cli = b.option(bool, "cli", "Enable comptime CLI parser and env module (default: true)") orelse true;
    const enable_http = b.option(bool, "http", "Enable HTTP Router/Client/Server module (default: true)") orelse true;

    const resolved_oom: OomMode = oom_opt orelse if (context_opt == .ambient) .panic else .@"error";
    const resolved_mem: MemBackend = mem_opt orelse if (gc_opt) |use_gc|
        (if (use_gc) .gc else .mimalloc)
    else
        .gc;

    const active_cfg: FeatureConfig = .{
        .context_mode = context_opt,
        .oom_mode = resolved_oom,
        .mem_backend = resolved_mem,
        .unicode_backend = unicode_opt,
        .regex_backend = regex_opt,
        .enable_strings = enable_strings,
        .enable_regex = enable_regex,
        .enable_collections = enable_collections,
        .enable_dod = enable_dod,
        .enable_sync = enable_sync,
        .enable_coro = enable_coro,
        .enable_errors = enable_errors,
        .enable_time = enable_time,
        .enable_json = enable_json,
        .enable_fs = enable_fs,
        .enable_cli = enable_cli,
        .enable_http = enable_http,
    };

    const primary_mods = buildModuleSet(b, target, optimize, active_cfg, true);

    // When imported as a dependency, skip standalone multi-backend test/example steps so
    // pure-Zig consumers (.mem=std, .unicode=zig, .regex=zig) never fetch optional C deps.
    if (b.dep_prefix.len != 0) return;

    const test_step = b.step("test", "Run all multi-configuration zig-high unit and integration tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = core_mod })).step);

    const gc_cfg: FeatureConfig = .{
        .context_mode = .ambient,
        .oom_mode = .panic,
        .mem_backend = .gc,
        .unicode_backend = .utf8proc,
        .regex_backend = .pcre2,
    };
    const test_gc_step = b.step("test-gc", "Run tests in ambient + Boehm GC + utf8proc + PCRE2 mode");
    const gc_mods = buildModuleSet(b, target, optimize, gc_cfg, false);
    addModuleTests(b, test_gc_step, gc_mods);
    test_step.dependOn(test_gc_step);

    const explicit_cfg: FeatureConfig = .{
        .context_mode = .explicit,
        .oom_mode = .@"error",
        .mem_backend = .std,
        .unicode_backend = .utf8proc,
        .regex_backend = .pcre2,
    };
    const test_explicit_step = b.step("test-explicit", "Run leak-checked tests in explicit + std + utf8proc + PCRE2 mode");
    const explicit_mods = buildModuleSet(b, target, optimize, explicit_cfg, false);
    addModuleTests(b, test_explicit_step, explicit_mods);
    test_step.dependOn(test_explicit_step);

    const pure_cfg: FeatureConfig = .{
        .context_mode = .ambient,
        .oom_mode = .panic,
        .mem_backend = .mimalloc,
        .unicode_backend = .zig,
        .regex_backend = .zig,
    };
    const test_pure_step = b.step("test-pure", "Run tests in ambient + mimalloc + zig unicode + zig regex mode");
    const pure_mods = buildModuleSet(b, target, optimize, pure_cfg, false);
    addModuleTests(b, test_pure_step, pure_mods);
    test_step.dependOn(test_pure_step);

    const zero_c_cfg: FeatureConfig = .{
        .context_mode = .explicit,
        .oom_mode = .@"error",
        .mem_backend = .std,
        .unicode_backend = .zig,
        .regex_backend = .zig,
    };
    const test_zero_c_step = b.step("test-zero-c", "Run pure-Zig zero-C tests in explicit + std + zig unicode + zig regex mode");
    const zero_c_mods = buildModuleSet(b, target, optimize, zero_c_cfg, false);
    addModuleTests(b, test_zero_c_step, zero_c_mods);
    test_step.dependOn(test_zero_c_step);

    const test_active_step = b.step("test-active", "Run tests for the active -D build configuration");
    addModuleTests(b, test_active_step, primary_mods);
    if (!std.meta.eql(active_cfg, gc_cfg) and
        !std.meta.eql(active_cfg, explicit_cfg) and
        !std.meta.eql(active_cfg, pure_cfg) and
        !std.meta.eql(active_cfg, zero_c_cfg))
    {
        test_step.dependOn(test_active_step);
    }

    const spatial_mod = b.createModule(.{
        .root_source_file = b.path("examples/libs/spatial.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_spatial_test = b.addRunArtifact(b.addTest(.{ .root_module = spatial_mod }));
    test_step.dependOn(&run_spatial_test.step);

    // Standard Zig integration & interop tests (`test-ergonomics`)
    const test_ergonomics_step = b.step("test-ergonomics", "Run zhigh ergonomics and std/module interop tests");
    const ergonomics_test_exe = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/ergonomics_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zhigh", .module = gc_mods.root },
                .{ .name = "spatial", .module = spatial_mod },
            },
        }),
    });
    const run_ergonomics_test = b.addRunArtifact(ergonomics_test_exe);
    test_ergonomics_step.dependOn(&run_ergonomics_test.step);
    test_step.dependOn(test_ergonomics_step);

    // Example executables built with standard `b.addExecutable` (`const zhigh = @import("zhigh");`)
    if (enable_strings and enable_regex and enable_collections and enable_dod and enable_sync) {
        const example_mods = buildModuleSet(b, target, optimize, .{
            .context_mode = .ambient,
            .oom_mode = .panic,
            .mem_backend = resolved_mem,
            .unicode_backend = unicode_opt,
            .regex_backend = regex_opt,
        }, false);

        const dod_exe = b.addExecutable(.{
            .name = "dod-pipeline",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/dod_pipeline.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zhigh", .module = example_mods.root },
                },
            }),
        });
        b.installArtifact(dod_exe);
        const run_dod = b.addRunArtifact(dod_exe);
        const run_dod_step = b.step("run-dod", "Run Data-Oriented Design & String/Regex pipeline example");
        run_dod_step.dependOn(&run_dod.step);

        const conc_exe = b.addExecutable(.{
            .name = "go-concurrency",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/go_concurrency.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zhigh", .module = example_mods.root },
                },
            }),
        });
        b.installArtifact(conc_exe);
        const run_conc = b.addRunArtifact(conc_exe);
        const run_conc_step = b.step("run-concurrency", "Run Go/Kotlin concurrency example");
        run_conc_step.dependOn(&run_conc.step);

        // Standard Zig executable importing std, pure-Zig `spatial`, `zhigh`, and `dod`
        const interop_exe = b.addExecutable(.{
            .name = "zig-interop",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/zig_interop.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zhigh", .module = example_mods.root },
                    .{ .name = "dod", .module = example_mods.dod.? },
                    .{ .name = "spatial", .module = spatial_mod },
                },
            }),
        });
        b.installArtifact(interop_exe);
        const run_interop = b.addRunArtifact(interop_exe);
        const run_interop_step = b.step("run-interop", "Run standard Zig library + zhigh interop example");
        run_interop_step.dependOn(&run_interop.step);

        if (enable_coro) {
            const coro_exe = b.addExecutable(.{
                .name = "stackless-coro",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("examples/stackless_coro.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "zhigh", .module = example_mods.root },
                    },
                }),
            });
            b.installArtifact(coro_exe);
            const run_coro = b.addRunArtifact(coro_exe);
            const run_coro_step = b.step("run-coro", "Run stackless coroutines and cooperative scheduler example");
            run_coro_step.dependOn(&run_coro.step);
        }

        if (enable_errors and enable_time and enable_json and enable_fs and enable_cli and enable_http) {
            const batteries_exe = b.addExecutable(.{
                .name = "batteries-app",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("examples/batteries_app.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "zhigh", .module = example_mods.root },
                    },
                }),
            });
            b.installArtifact(batteries_exe);
            const run_batteries = b.addRunArtifact(batteries_exe);
            const run_batteries_step = b.step("run-batteries", "Run everyday batteries (CLI, JSON, FS, Proc, Time, Errors, HTTP) example");
            run_batteries_step.dependOn(&run_batteries.step);

            const closures_exe = b.addExecutable(.{
                .name = "closures-and-lambdas",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("examples/closures_and_lambdas.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "zhigh", .module = example_mods.root },
                    },
                }),
            });
            b.installArtifact(closures_exe);
            const run_closures = b.addRunArtifact(closures_exe);
            const run_closures_step = b.step("run-closures", "Run first-class closures, lambdas, bind, and op combinators example");
            run_closures_step.dependOn(&run_closures.step);
            const run_lambdas_step = b.step("run-lambdas", "Alias for run-closures");
            run_lambdas_step.dependOn(&run_closures.step);
        }
    }

    const host_has_extensions = @hasDecl(@import("std").zig, "has_zhigh_extensions");
    const test_extensions_step = b.step("test-extensions", "Run compiler extension tests (requires compiler/out/bin/zig)");
    const run_extensions_step = b.step("run-extensions", "Run compiler extensions tour example (requires compiler/out/bin/zig)");
    const run_ext_pipeline_step = b.step("run-ext-pipeline", "Run extended compiler DOD + Sequence + ?. pipeline example");
    const run_ext_concurrency_step = b.step("run-ext-concurrency", "Run extended compiler lexical-closure concurrency example");
    const run_ext_web_step = b.step("run-ext-web", "Run extended compiler inline-closure HTTP + JSON + ?. example");
    const run_ext_all_step = b.step("run-ext-all", "Run all extended compiler examples (requires compiler/out/bin/zig)");

    if (host_has_extensions) {
        const ext_test_mods = buildModuleSet(b, target, optimize, gc_cfg, false);
        const ext_test_exe = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/compiler_extensions_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zhigh", .module = ext_test_mods.root },
                },
            }),
        });
        const run_ext_test = b.addRunArtifact(ext_test_exe);
        test_extensions_step.dependOn(&run_ext_test.step);
        test_step.dependOn(test_extensions_step);

        if (enable_strings and enable_regex and enable_collections and enable_dod and enable_sync) {
            const ext_ex_mods = buildModuleSet(b, target, optimize, .{
                .context_mode = .ambient,
                .oom_mode = .panic,
                .mem_backend = resolved_mem,
                .unicode_backend = unicode_opt,
                .regex_backend = regex_opt,
            }, false);

            const ExtEntry = struct {
                exe_name: []const u8,
                src_path: []const u8,
                step: *std.Build.Step,
                requires_web: bool = false,
            };
            const ext_entries = [_]ExtEntry{
                .{ .exe_name = "compiler-extensions", .src_path = "examples/compiler_extensions.zig", .step = run_extensions_step },
                .{ .exe_name = "ext-data-pipeline", .src_path = "examples/ext_data_pipeline.zig", .step = run_ext_pipeline_step },
                .{ .exe_name = "ext-concurrency", .src_path = "examples/ext_concurrency.zig", .step = run_ext_concurrency_step },
                .{ .exe_name = "ext-web-service", .src_path = "examples/ext_web_service.zig", .step = run_ext_web_step, .requires_web = true },
            };

            for (ext_entries) |entry| {
                if (entry.requires_web and (!enable_json or !enable_http)) continue;
                const exe = b.addExecutable(.{
                    .name = entry.exe_name,
                    .root_module = b.createModule(.{
                        .root_source_file = b.path(entry.src_path),
                        .target = target,
                        .optimize = optimize,
                        .imports = &.{
                            .{ .name = "zhigh", .module = ext_ex_mods.root },
                        },
                    }),
                });
                b.installArtifact(exe);
                const run_art = b.addRunArtifact(exe);
                entry.step.dependOn(&run_art.step);
                run_ext_all_step.dependOn(&run_art.step);
            }
        }
    } else {
        const notice_msg = "Note: zhigh compiler extensions require the patched compiler (run ./compiler/build_fork.sh, then ./compiler/out/bin/zig build run-ext-all).";
        const ext_run_steps = [_]*std.Build.Step{
            run_extensions_step,
            run_ext_pipeline_step,
            run_ext_concurrency_step,
            run_ext_web_step,
            run_ext_all_step,
        };
        for (ext_run_steps) |step| {
            const notice_run = b.addSystemCommand(&.{ "echo", notice_msg });
            step.dependOn(&notice_run.step);
        }

        const notice_test = b.addSystemCommand(&.{
            "echo",
            "Note: skipping test-extensions on stock Zig 0.17.0 (use ./compiler/out/bin/zig build test-extensions).",
        });
        test_extensions_step.dependOn(&notice_test.step);
    }

    // Documentation builder (`zig build docs`) and runnable guide doctests (`zig build test-docs`)
    const doc_host_zhigh = if (target.query.isNative())
        gc_mods.root
    else
        buildModuleSet(b, b.graph.host, optimize, gc_cfg, false).root;

    const docgen_exe = b.addExecutable(.{
        .name = "zhigh-docgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/docgen.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zhigh", .module = doc_host_zhigh },
            },
        }),
    });

    const gen_docs = b.addRunArtifact(docgen_exe);
    gen_docs.addArg("build");
    gen_docs.addFileArg2(b.path("docs/guide.md"), .{});
    gen_docs.addDirectoryArg2(b.path("src"), .{});
    const docs_out = gen_docs.addOutputDirectoryArg2("docs", .{});
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_out,
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Build zig-high HTML & Markdown documentation into zig-out/docs");
    docs_step.dependOn(&install_docs.step);

    const extract_doctests = b.addRunArtifact(docgen_exe);
    extract_doctests.addArg("doctest");
    extract_doctests.addFileArg2(b.path("docs/guide.md"), .{});
    const doctest_zig = extract_doctests.addOutputFileArg2("guide_doctests.zig", .{});
    if (host_has_extensions) extract_doctests.addArg("--ext");

    const doctest_exe = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = doctest_zig,
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zhigh", .module = gc_mods.root },
            },
        }),
    });
    const run_doctests = b.addRunArtifact(doctest_exe);
    const test_docs_step = b.step("test-docs", "Compile and run code examples from docs/guide.md");
    test_docs_step.dependOn(&run_doctests.step);
    test_step.dependOn(test_docs_step);
}

pub const ToolchainBootstrap = struct {
    dep: *std.Build.Dependency,
    step: *std.Build.Step,
};

/// Registers a lazy `"toolchain"` build step on a consumer package `b` that incrementally
/// ensures `zig-high`'s extended `0.17.0+zhigh` compiler (`compiler/out/bin/zig`) is built.
pub fn addToolchainStep(b: *std.Build) ToolchainBootstrap {
    const high = b.dependency("zig_high", .{
        .mem = MemBackend.std,
        .unicode = UnicodeBackend.zig,
        .regex = RegexBackend.zig,
    });
    const bootstrap_exe = b.addExecutable(.{
        .name = "ensure-zhigh-compiler",
        .root_module = b.createModule(.{
            .root_source_file = high.path("compiler/ensure_compiler.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const compiler = b.addRunArtifact(bootstrap_exe);
    compiler.addDirectoryArg2(high.path("compiler"), .{ .make_absolute = true });
    compiler.addArg(b.graph.zig_exe);
    compiler.has_side_effects = true;
    const tc_step = b.step("toolchain", "Incrementally build the zig-high compiler dependency");
    tc_step.dependOn(&compiler.step);
    return .{
        .dep = high,
        .step = &compiler.step,
    };
}

/// Re-invokes `b`'s named steps under `zig-high`'s patched `0.17.0+zhigh` compiler (`compiler/out/bin/zig`).
pub fn bootstrap(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    comptime step_names: anytype,
) void {
    bootstrapWithArgs(b, target, optimize, step_names, &.{});
}

/// Re-invokes `b`'s named steps under `zig-high`'s patched `0.17.0+zhigh` compiler, forwarding `extra_args`.
pub fn bootstrapWithArgs(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    comptime step_names: anytype,
    extra_args: []const []const u8,
) void {
    const tc = addToolchainStep(b);
    inline for (step_names) |name| {
        const child = b.addSystemCommand(&.{"env"});
        child.addFileArg2(tc.dep.path("compiler/out/bin/zig"), .{ .make_absolute = true });
        child.addArgs(&.{ "build", name, b.fmt("-Doptimize={t}", .{optimize}) });
        if (!target.query.isNative()) {
            child.addArg(b.fmt("-Dtarget={s}", .{target.query.zigTriple(b.allocator) catch @panic("OOM")}));
            child.addArg(b.fmt("-Dcpu={s}", .{target.query.serializeCpuAlloc(b.allocator) catch @panic("OOM")}));
        }
        child.addArgs(extra_args);
        child.addArg("--cache-dir");
        child.addDirectoryArg2(.{ .relative = .{ .base = .local_cache, .sub_path = "zhigh" } }, .{ .make_absolute = true });
        child.addArg("--prefix");
        child.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix } }, .{ .make_absolute = true });
        child.setCwd(b.path("."));
        child.removeEnvironmentVariable("ZIG_LIB_DIR");
        child.has_side_effects = true;
        child.step.dependOn(tc.step);
        const step = if (comptime std.mem.eql(u8, name, "install"))
            b.getInstallStep()
        else if (comptime std.mem.eql(u8, name, "uninstall"))
            b.getUninstallStep()
        else
            b.step(name, "Build with the zig-high compiler");
        step.dependOn(&child.step);
    }
}
