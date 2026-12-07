const std = @import("std");
const Translator = @import("translate_c").Translator;
const High = @import("zig_high");

fn detectIosSdkPath(b: *std.Build, is_simulator: bool) []const u8 {
    const sdk_name = if (is_simulator) "iphonesimulator" else "iphoneos";
    var code: u8 = 0;
    const out = b.runAllowFail(&.{
        "/usr/bin/env",
        "DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer",
        "xcrun",
        "--sdk",
        sdk_name,
        "--show-sdk-path",
    }, &code, .ignore) catch "";
    const trimmed = std.mem.trim(u8, out, " \r\n\t");
    if (trimmed.len > 0) return trimmed;
    return if (is_simulator)
        "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk"
    else
        "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk";
}

fn addIosSdkPaths(b: *std.Build, mod: *std.Build.Module, sdk_path: []const u8) void {
    mod.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk_path}) });
    mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk_path}) });
    mod.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sdk_path}) });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_macos = (target.result.os.tag == .macos);
    const is_ios = (target.result.os.tag == .ios);
    const is_ios_sim = is_ios and (target.result.abi == .simulator);
    const is_android = (target.result.os.tag == .linux) and (target.result.abi == .android or target.result.abi == .androideabi);
    const is_web = (target.result.cpu.arch.isWasm() or target.result.os.tag == .emscripten);
    const ios_sdk_path = if (is_ios)
        (b.option([]const u8, "ios-sdk-path", "Override iOS/iOS-Simulator SDK path") orelse detectIosSdkPath(b, is_ios_sim))
    else
        "";

    const context = b.option(High.ContextMode, "context", "zig-high context mode") orelse .ambient;
    const enable_skia = b.option(bool, "skia", "Enable Skia rendering backend and translate-c headers") orelse !is_web;
    const wasm_support = b.option(bool, "wasm-support", "Enable WasmShell, Linux ARM64 VM, and Wasm hot-reload") orelse (!is_web and !is_ios and !is_android);
    const app_options = b.addOptions();
    app_options.addOption(bool, "system_tests", b.option(bool, "system-tests", "Include inherited tests requiring sockets, PTYs, media fixtures, and editor compiler assets") orelse false);
    app_options.addOption(bool, "enable_skia", enable_skia);
    app_options.addOption(bool, "wasm_support", wasm_support);
    const high = b.dependency("zig_high", .{
        .target = target,
        .optimize = optimize,
        .context = context,
        .oom = b.option(High.OomMode, "oom", "zig-high allocation failure behavior") orelse (if (context == .ambient) High.OomMode.panic else High.OomMode.@"error"),
        .mem = b.option(High.MemBackend, "mem", "zig-high allocator backend") orelse .std,
        .unicode = b.option(High.UnicodeBackend, "unicode", "Unicode backend") orelse .zig,
        .regex = b.option(High.RegexBackend, "regex", "Regex backend") orelse .zig,
    });

    const graphics = b.addModule("graphics", .{
        .root_source_file = b.path("src/graphics/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const skia = b.addModule("skia", .{
        .root_source_file = b.path("src/skia/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "graphics", .module = graphics }},
    });
    if (enable_skia) {
        // Translator runs on the build host even when its output targets another OS.
        const tc = b.dependency("translate_c", .{ .optimize = .fast });
        const bindings = Translator.init(tc, .{
            .name = "skia_headers",
            .c_source_file = b.path("vendor/skiasharp/include/c/skia.h"),
            .target = target,
            .optimize = optimize,
            .default_init = false,
        });
        bindings.addIncludePath(b.path("vendor/skiasharp"));
        const headers = b.step("headers", "Parse Skia headers with the zig-testing translate-c fork");
        headers.dependOn(&bindings.run.step);
        b.getInstallStep().dependOn(&b.addInstallFile(bindings.output_file, "include/skia.zig").step);
        skia.addImport("skia_headers", bindings.mod);
        const lib_dir: std.Build.LazyPath = if (b.option([]const u8, "skia-lib-dir", "Directory containing libSkiaSharp")) |dir| .{ .cwd_relative = dir } else b.path("../editor/vendor/skiasharp/lib");
        skia.addLibraryPath(lib_dir);
        skia.addRPath(lib_dir);
        skia.linkSystemLibrary("SkiaSharp", .{});
    }

    const platform = b.addModule("platform", .{
        .root_source_file = b.path("src/platform/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "graphics", .module = graphics }, .{ .name = "skia", .module = skia } },
    });
    const ui = b.addModule("ui", .{
        .root_source_file = b.path("src/ui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "graphics", .module = graphics }, .{ .name = "skia", .module = skia }, .{ .name = "platform", .module = platform } },
    });
    const options_mod = app_options.createModule();
    skia.addImport("app_options", options_mod);
    platform.addImport("app_options", options_mod);
    ui.addImport("app_options", options_mod);
    if (is_macos) {
        for ([_][]const u8{ "Cocoa", "Metal", "QuartzCore", "CoreFoundation", "CoreGraphics", "CoreText", "PDFKit", "AVFoundation", "CoreMedia", "CoreVideo" }) |name|
            ui.linkFramework(name, .{});
        platform.linkFramework("Cocoa", .{});
        platform.linkFramework("PDFKit", .{});
        platform.linkSystemLibrary("objc", .{});
    } else if (is_ios) {
        addIosSdkPaths(b, skia, ios_sdk_path);
        addIosSdkPaths(b, platform, ios_sdk_path);
        addIosSdkPaths(b, ui, ios_sdk_path);
        for ([_][]const u8{ "UIKit", "Foundation", "Metal", "QuartzCore", "CoreFoundation", "CoreGraphics", "CoreText", "AVFoundation", "CoreMedia", "CoreVideo" }) |name| {
            ui.linkFramework(name, .{});
            platform.linkFramework(name, .{});
        }
        platform.linkSystemLibrary("objc", .{});
    } else if (is_android) {
        for ([_][]const u8{ "android", "log", "EGL", "GLESv3" }) |lib| {
            platform.linkSystemLibrary(lib, .{});
        }
    }
    const app = b.addModule("zig_app", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "graphics", .module = graphics },
            .{ .name = "skia", .module = skia },
            .{ .name = "platform", .module = platform },
            .{ .name = "ui", .module = ui },
            .{ .name = "zhigh", .module = high.module("zhigh") },
        },
    });
    const tests = b.step("test", "Run extracted framework and zig-app integration tests");
    for ([_]*std.Build.Module{ graphics, skia, platform, ui, app }) |mod| {
        if (!enable_skia and mod == skia) continue;
        const t = b.addTest(.{ .root_module = mod });
        tests.dependOn(&b.addRunArtifact(t).step);
    }
    const example = b.addLibrary(.{
        .name = "zig_app_counter",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/counter.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zig_app", .module = app }},
        }),
    });
    const examples = b.step("examples", "Build the hot-reloadable zig-high counter app");
    examples.dependOn(&b.addInstallArtifact(example, .{}).step);
    b.getInstallStep().dependOn(examples);
    if (target.result.os.tag == .macos) {
        const host = b.addExecutable(.{
            .name = "zig-app",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/host.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zig_app", .module = app }},
            }),
        });
        b.installArtifact(host);
        const run = b.addRunArtifact(host);
        run.step.dependOn(b.getInstallStep());
        b.step("run", "Launch the counter in the native macOS host").dependOn(&run.step);
    }
}
