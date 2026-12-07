//! Native iOS UIKit + `UIScene` Lifecycle + Metal (`CAMetalLayer`) + `CADisplayLink` Window Host (`src/platform/ios/uikit_window.zig`).
//!
//! Uses zero-`@cImport` Objective-C runtime (`objc.zig`) to register:
//!   - `SkoreMetalView` (`UIView` subclass whose `+layerClass` returns `CAMetalLayer` and maps `UITouch`
//!     events into `PlatformContext` pointer/scroll coordinates)
//!   - `SkoreViewController` (`UIViewController` supporting free rotation on iPad / landscape on iPhone, hides status bar / home indicator)
//!   - `SkoreSceneDelegate` (`UIResponder <UIWindowSceneDelegate>` creating `UIWindow` via `initWithWindowScene:`,
//!     attaching `SkoreViewController` + `SkoreMetalView`, and driving `CADisplayLink`)
//!   - `SkoreAppDelegate` (`UIResponder <UIApplicationDelegate>` initializing Metal + Skia `DirectContext`
//!     and vending `UISceneConfiguration` for the required iOS `UIScene` lifecycle)

const std = @import("std");
const skia = @import("skia");
const app_api = @import("../app_api.zig");
const state_store = @import("../state_store.zig");
const objc = @import("../macos/objc.zig");
const bundle = @import("../bundle.zig");
const fs_util = @import("../fs_util.zig");
const touch_gesture = @import("../touch_gesture.zig");
const wasm_sync = @import("../wasm_sync.zig");
const watchdog = @import("../watchdog.zig");

const UIEdgeInsets = extern struct {
    top: objc.CGFloat,
    left: objc.CGFloat,
    bottom: objc.CGFloat,
    right: objc.CGFloat,
};

pub extern "c" fn UIApplicationMain(
    argc: c_int,
    argv: ?[*]?[*:0]u8,
    principalClassName: objc.id,
    delegateClassName: objc.id,
) c_int;

extern "c" fn app_init(ctx: *app_api.PlatformContext) void;
extern "c" fn app_tick(ctx: *app_api.PlatformContext) bool;
extern "c" fn app_deinit(ctx: *app_api.PlatformContext) void;

pub const Config = struct {
    title: [*:0]const u8 = "Lightning",
    width: f64 = 1194,
    height: f64 = 834,
    dylib_path: [*:0]const u8 = "",
    wasm_path: ?[*:0]const u8 = null,
    hot_wasm: bool = false,
    max_frames: ?usize = null,
    bench: bool = false,
    metrics_json_path: ?[]const u8 = null,
    trace_path: ?[]const u8 = null,
    scenario: ?[]const u8 = null,
    screenshot_path: ?[]const u8 = null,
    empty_workspace: bool = false,
    initial_workspace: ?[]const u8 = null,
    stall_panic_ms: ?u32 = null,
    stall_warn_ms: ?u32 = null,
    external_events_pending: ?*const fn () bool = null,
    keep_screen_awake: bool = false,
};

const HostRuntimeState = struct {
    gpu_initialized: bool = false,
    window: objc.id = null,
    metal_view: objc.id = null,
    metal_layer: objc.id = null,
    mtl_device: objc.id = null,
    mtl_queue: objc.id = null,
    display_link: objc.id = null,
    gr_context: ?skia.DirectContext = null,
    font_mgr: ?skia.FontMgr = null,
    backbuffer_surface: ?skia.Surface = null,
    host_store: state_store.StateStore,
    host_snapshot: state_store.SnapshotBuffer,
    ctx: app_api.PlatformContext = .{},
    prev_w: f32 = 0,
    prev_h: f32 = 0,
    prev_scale: f32 = 0,
    keyboard_bottom_inset: f32 = 0.0,
    touch: touch_gesture.TouchGestureRecognizer = .{},
    redraw_frames_remaining: u8 = 3,
    max_frames: ?usize = null,
    frames_rendered: usize = 0,
    test_scenario: ?[]const u8 = null,
    scenario_triggered: bool = false,
    mobile_wasm: ?wasm_sync.MobileWasmRuntime = null,
    render_watchdog: watchdog.RenderWatchdog = undefined,
    watchdog_started: bool = false,
    last_idle_poll_ns: u64 = 0,
    last_edit_key: app_api.KeyCode = .none,
    last_edit_key_ns: u64 = 0,
    last_ctrl_byte: u8 = 0,
    last_ctrl_ns: u64 = 0,
    key_commands_array: objc.id = null,
};

var g_ios_host: ?*HostRuntimeState = null;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn write(fd: c_int, buf: [*]const u8, nbyte: usize) isize;
extern "c" fn exit(status: c_int) noreturn;

fn parseEnvMaxFrames() ?usize {
    const raw = getenv("LIGHTNING_TEST_MAX_FRAMES") orelse getenv("SKOREPAD_TEST_MAX_FRAMES") orelse return null;
    const slice = std.mem.span(raw);
    if (slice.len == 0) return null;
    return std.fmt.parseInt(usize, slice, 10) catch null;
}

fn parseEnvScenario() ?[]const u8 {
    const raw = getenv("LIGHTNING_IOS_TEST_SCENARIO") orelse getenv("LIGHTNING_SCENARIO") orelse return null;
    const slice = std.mem.span(raw);
    if (slice.len == 0) return null;
    return slice;
}

pub fn run(cfg: Config) !void {
    const state = try std.heap.c_allocator.create(HostRuntimeState);
    state.* = .{
        .host_store = state_store.StateStore.init(std.heap.c_allocator),
        .host_snapshot = state_store.SnapshotBuffer.init(std.heap.c_allocator),
        .max_frames = cfg.max_frames orelse parseEnvMaxFrames(),
        .test_scenario = cfg.scenario orelse parseEnvScenario(),
    };
    g_ios_host = state;

    registerObjcClasses();

    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    _ = UIApplicationMain(0, null, null, objc.nsString("SkoreAppDelegate"));
}

fn registerObjcClasses() void {
    // 1. SkoreMetalView : UIView
    if (objc.objc_getClass("SkoreMetalView") == null) {
        const UIView = objc.objc_getClass("UIView");
        const view_cls = objc.objc_allocateClassPair(UIView, "SkoreMetalView", 0);
        // Must use `object_getClass(view_cls)` to obtain the metaclass for class method `+layerClass`
        const meta_cls = objc.object_getClass(@ptrCast(view_cls));
        if (objc.objc_getProtocol("UIKeyInput")) |proto| {
            _ = objc.class_addProtocol(view_cls, proto);
        }
        if (objc.objc_getProtocol("UITextInputTraits")) |proto| {
            _ = objc.class_addProtocol(view_cls, proto);
        }
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("autocapitalizationType"), @ptrCast(&viewAutocapitalizationType), "q@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("autocorrectionType"), @ptrCast(&viewAutocorrectionType), "q@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("spellCheckingType"), @ptrCast(&viewSpellCheckingType), "q@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("smartQuotesType"), @ptrCast(&viewSmartQuotesType), "q@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("smartDashesType"), @ptrCast(&viewSmartDashesType), "q@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("smartInsertDeleteType"), @ptrCast(&viewSmartInsertDeleteType), "q@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("inlinePredictionType"), @ptrCast(&viewInlinePredictionType), "q@:");
        _ = objc.class_addMethod(meta_cls, objc.sel_registerName("layerClass"), @ptrCast(&viewLayerClass), "#@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("canBecomeFirstResponder"), @ptrCast(&viewCanBecomeFirstResponder), "B@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("hasText"), @ptrCast(&viewHasText), "B@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("insertText:"), @ptrCast(&viewInsertText), "v@:@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("deleteBackward"), @ptrCast(&viewDeleteBackward), "v@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("canPerformAction:withSender:"), @ptrCast(&viewCanPerformAction), "B@::@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("paste:"), @ptrCast(&responderPaste), "v@:@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("copy:"), @ptrCast(&responderCopy), "v@:@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("cut:"), @ptrCast(&responderCut), "v@:@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("selectAll:"), @ptrCast(&responderSelectAll), "v@:@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("keyCommands"), @ptrCast(&responderKeyCommands), "@@:");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("onCtrlKeyCommand:"), @ptrCast(&responderCtrlKeyCommand), "v@:@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("pressesBegan:withEvent:"), @ptrCast(&viewPressesBegan), "v@:@@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("touchesBegan:withEvent:"), @ptrCast(&viewTouchesBegan), "v@:@@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("touchesMoved:withEvent:"), @ptrCast(&viewTouchesMoved), "v@:@@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("touchesEnded:withEvent:"), @ptrCast(&viewTouchesEnded), "v@:@@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("touchesCancelled:withEvent:"), @ptrCast(&viewTouchesEnded), "v@:@@");
        _ = objc.class_addMethod(view_cls, objc.sel_registerName("layoutSubviews"), @ptrCast(&viewLayoutSubviews), "v@:");
        objc.objc_registerClassPair(view_cls);
    }

    // 2. SkoreViewController : UIViewController
    if (objc.objc_getClass("SkoreViewController") == null) {
        const UIViewController = objc.objc_getClass("UIViewController");
        const vc_cls = objc.objc_allocateClassPair(UIViewController, "SkoreViewController", 0);
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("canBecomeFirstResponder"), @ptrCast(&viewCanBecomeFirstResponder), "B@:");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("canPerformAction:withSender:"), @ptrCast(&vcCanPerformAction), "B@::@");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("paste:"), @ptrCast(&responderPaste), "v@:@");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("copy:"), @ptrCast(&responderCopy), "v@:@");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("cut:"), @ptrCast(&responderCut), "v@:@");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("selectAll:"), @ptrCast(&responderSelectAll), "v@:@");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("keyCommands"), @ptrCast(&responderKeyCommands), "@@:");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("onCtrlKeyCommand:"), @ptrCast(&responderCtrlKeyCommand), "v@:@");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("pressesBegan:withEvent:"), @ptrCast(&vcPressesBegan), "v@:@@");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("supportedInterfaceOrientations"), @ptrCast(&vcSupportedOrientations), "Q@:");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("shouldAutorotate"), @ptrCast(&vcShouldAutorotate), "B@:");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("viewDidLayoutSubviews"), @ptrCast(&vcViewDidLayoutSubviews), "v@:");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("prefersStatusBarHidden"), @ptrCast(&vcPrefersStatusBarHidden), "B@:");
        _ = objc.class_addMethod(vc_cls, objc.sel_registerName("prefersHomeIndicatorAutoHidden"), @ptrCast(&vcPrefersHomeIndicatorAutoHidden), "B@:");
        objc.objc_registerClassPair(vc_cls);
    }

    // 3. SkoreSceneDelegate : UIResponder <UIWindowSceneDelegate, UISceneDelegate>
    if (objc.objc_getClass("SkoreSceneDelegate") == null) {
        const UIResponder = objc.objc_getClass("UIResponder");
        const scene_cls = objc.objc_allocateClassPair(UIResponder, "SkoreSceneDelegate", 0);
        if (objc.objc_getProtocol("UISceneDelegate")) |proto| {
            _ = objc.class_addProtocol(scene_cls, proto);
        }
        if (objc.objc_getProtocol("UIWindowSceneDelegate")) |proto| {
            _ = objc.class_addProtocol(scene_cls, proto);
        }
        _ = objc.class_addMethod(scene_cls, objc.sel_registerName("window"), @ptrCast(&getWindow), "@@:");
        _ = objc.class_addMethod(scene_cls, objc.sel_registerName("setWindow:"), @ptrCast(&setWindow), "v@:@");
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("scene:willConnectToSession:options:"),
            @ptrCast(&sceneWillConnectToSession),
            "v@:@@@",
        );
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("sceneDidBecomeActive:"),
            @ptrCast(&sceneDidBecomeActive),
            "v@:@",
        );
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("sceneWillEnterForeground:"),
            @ptrCast(&sceneDidBecomeActive),
            "v@:@",
        );
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("sceneWillResignActive:"),
            @ptrCast(&sceneWillResignActive),
            "v@:@",
        );
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("sceneDidEnterBackground:"),
            @ptrCast(&sceneWillResignActive),
            "v@:@",
        );
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("sceneDidDisconnect:"),
            @ptrCast(&sceneDidDisconnect),
            "v@:@",
        );
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("onDisplayLink:"),
            @ptrCast(&onDisplayLinkTick),
            "v@:@",
        );
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("onKeyboardWillChangeFrame:"),
            @ptrCast(&onKeyboardWillChangeFrame),
            "v@:@",
        );
        _ = objc.class_addMethod(
            scene_cls,
            objc.sel_registerName("onKeyboardWillHide:"),
            @ptrCast(&onKeyboardWillHide),
            "v@:@",
        );
        objc.objc_registerClassPair(scene_cls);
    }

    // 4. SkoreAppDelegate : UIResponder <UIApplicationDelegate>
    if (objc.objc_getClass("SkoreAppDelegate") == null) {
        const UIResponder = objc.objc_getClass("UIResponder");
        const del_cls = objc.objc_allocateClassPair(UIResponder, "SkoreAppDelegate", 0);
        if (objc.objc_getProtocol("UIApplicationDelegate")) |proto| {
            _ = objc.class_addProtocol(del_cls, proto);
        }
        _ = objc.class_addMethod(del_cls, objc.sel_registerName("window"), @ptrCast(&getWindow), "@@:");
        _ = objc.class_addMethod(del_cls, objc.sel_registerName("setWindow:"), @ptrCast(&setWindow), "v@:@");
        _ = objc.class_addMethod(
            del_cls,
            objc.sel_registerName("application:didFinishLaunchingWithOptions:"),
            @ptrCast(&appDidFinishLaunching),
            "B@:@@",
        );
        _ = objc.class_addMethod(
            del_cls,
            objc.sel_registerName("application:configurationForConnectingSceneSession:options:"),
            @ptrCast(&appConfigForConnectingSceneSession),
            "@@:@@@",
        );
        _ = objc.class_addMethod(
            del_cls,
            objc.sel_registerName("applicationWillTerminate:"),
            @ptrCast(&appWillTerminate),
            "v@:@",
        );
        _ = objc.class_addMethod(
            del_cls,
            objc.sel_registerName("onDisplayLink:"),
            @ptrCast(&onDisplayLinkTick),
            "v@:@",
        );
        objc.objc_registerClassPair(del_cls);
    }
}

fn getWindow(_: objc.id, _: objc.SEL) callconv(.c) objc.id {
    const host = g_ios_host orelse return null;
    return host.window;
}

fn setWindow(_: objc.id, _: objc.SEL, new_win: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    host.window = new_win;
}

fn viewLayerClass(_: objc.id, _: objc.SEL) callconv(.c) objc.Class {
    return objc.objc_getClass("CAMetalLayer");
}

fn viewCanBecomeFirstResponder(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

fn viewHasText(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

fn viewAutocapitalizationType(_: objc.id, _: objc.SEL) callconv(.c) isize {
    return 0; // UITextAutocapitalizationTypeNone
}

fn viewAutocorrectionType(_: objc.id, _: objc.SEL) callconv(.c) isize {
    return 1; // UITextAutocorrectionTypeNo
}

fn viewSpellCheckingType(_: objc.id, _: objc.SEL) callconv(.c) isize {
    return 1; // UITextSpellCheckingTypeNo
}

fn viewSmartQuotesType(_: objc.id, _: objc.SEL) callconv(.c) isize {
    return 1; // UITextSmartQuotesTypeNo
}

fn viewSmartDashesType(_: objc.id, _: objc.SEL) callconv(.c) isize {
    return 1; // UITextSmartDashesTypeNo
}

fn viewSmartInsertDeleteType(_: objc.id, _: objc.SEL) callconv(.c) isize {
    return 1; // UITextSmartInsertDeleteTypeNo
}

fn viewInlinePredictionType(_: objc.id, _: objc.SEL) callconv(.c) isize {
    return 1; // UITextInlinePredictionTypeNo
}

fn viewInsertText(_: objc.id, _: objc.SEL, ns_text: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    if (ns_text == null) return;
    const cstr_ptr = objc.msgSend0(ns_text, ?[*:0]const u8, "UTF8String") orelse return;
    const slice = std.mem.span(cstr_ptr);
    if (slice.len == 0) return;
    if (std.mem.eql(u8, slice, "\n") or std.mem.eql(u8, slice, "\r")) {
        host.ctx.pushKeyEvent(.{ .key = .enter });
    } else if (std.mem.eql(u8, slice, "\t")) {
        host.ctx.pushKeyEvent(.{ .key = .tab });
    } else if (std.mem.eql(u8, slice, "\x1b")) {
        host.ctx.pushKeyEvent(.{ .key = .escape });
    } else if (slice.len == 1 and (slice[0] < 0x20 or slice[0] == 0x7F)) {
        if (slice[0] == 0x7F) {
            host.ctx.pushKeyEvent(.{ .key = .backspace });
            host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
            return;
        }
        const kc = ctrlByteToKeyCode(slice[0]);
        if (kc != .none) {
            pushCtrlKeyDedup(host, .{ .key = kc, .ctrl = true });
        }
        return;
    } else {
        host.ctx.pushTextInput(slice);
    }
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
}

fn viewDeleteBackward(_: objc.id, _: objc.SEL) callconv(.c) void {
    const host = g_ios_host orelse return;
    host.ctx.pushKeyEvent(.{ .key = .backspace });
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
}

fn iosGetClipboardImpl(buf_ptr: ?[*]u8, buf_cap: usize) callconv(.c) usize {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const UIPasteboard = objc.objc_getClass("UIPasteboard");
    if (UIPasteboard == null) return 0;
    const pb = objc.msgSend0(UIPasteboard, objc.id, "generalPasteboard");
    if (pb == null) return 0;
    if (!objc.msgSend0(pb, bool, "hasStrings")) return 0;
    const ns_str = objc.msgSend0(pb, objc.id, "string");
    if (ns_str == null) return 0;
    const c_str = objc.msgSend0(ns_str, ?[*:0]const u8, "UTF8String") orelse return 0;
    const slice = std.mem.span(c_str);
    if (buf_ptr) |bp| {
        if (buf_cap > 0) {
            const n = @min(slice.len, buf_cap);
            @memcpy(bp[0..n], slice[0..n]);
        }
    }
    return slice.len;
}

fn iosSetClipboardImpl(ptr: [*]const u8, len: usize) callconv(.c) void {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const UIPasteboard = objc.objc_getClass("UIPasteboard");
    if (UIPasteboard == null) return;
    const pb = objc.msgSend0(UIPasteboard, objc.id, "generalPasteboard");
    if (pb == null) return;

    const NSString = objc.objc_getClass("NSString");
    const str_alloc = objc.msgSend0(NSString, objc.id, "alloc");
    const ns_str = objc.msgSend3(
        str_alloc,
        objc.id,
        "initWithBytes:length:encoding:",
        ptr,
        len,
        @as(usize, 4), // NSUTF8StringEncoding = 4
    );
    if (ns_str != null) {
        _ = objc.msgSend1(pb, void, "setString:", ns_str);
        _ = objc.msgSend0(ns_str, void, "release");
    }
}

fn pushEditShortcutKey(host: *HostRuntimeState, key: app_api.KeyCode) void {
    const now_ns = objc.getMonotonicNs();
    if (host.last_edit_key == key and (now_ns -| host.last_edit_key_ns) < 25 * std.time.ns_per_ms) {
        return;
    }
    const existing_count = @min(host.ctx.key_event_count, host.ctx.key_events.len);
    for (host.ctx.key_events[0..existing_count]) |ev| {
        if (ev.key == key and ev.cmd and !ev.ctrl and !ev.alt and !ev.shift) {
            host.last_edit_key = key;
            host.last_edit_key_ns = now_ns;
            return;
        }
    }
    host.ctx.pushKeyEvent(.{ .key = key, .cmd = true });
    host.last_edit_key = key;
    host.last_edit_key_ns = now_ns;
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
}

fn canPerformEditAction(self_obj: objc.id, cmd_sel: objc.SEL, super_cls_name: [*:0]const u8, action: objc.SEL, sender: objc.id) bool {
    if (action == objc.sel_registerName("paste:")) {
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);
        if (objc.objc_getClass("UIPasteboard")) |UIPasteboard| {
            if (objc.msgSend0(UIPasteboard, objc.id, "generalPasteboard")) |pb| {
                if (objc.msgSend0(pb, bool, "hasStrings") or objc.msgSend0(pb, bool, "hasImages")) {
                    return true;
                }
            }
        }
        return false;
    }
    if (action == objc.sel_registerName("copy:") or
        action == objc.sel_registerName("cut:") or
        action == objc.sel_registerName("selectAll:"))
    {
        return true;
    }
    var sup = objc.objc_super{
        .receiver = self_obj,
        .super_class = objc.objc_getClass(super_cls_name),
    };
    return objc.msgSendSuper2(&sup, bool, cmd_sel, action, sender);
}

fn viewCanPerformAction(self_obj: objc.id, cmd_sel: objc.SEL, action: objc.SEL, sender: objc.id) callconv(.c) bool {
    return canPerformEditAction(self_obj, cmd_sel, "UIView", action, sender);
}

fn vcCanPerformAction(self_obj: objc.id, cmd_sel: objc.SEL, action: objc.SEL, sender: objc.id) callconv(.c) bool {
    return canPerformEditAction(self_obj, cmd_sel, "UIViewController", action, sender);
}

fn responderPaste(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    pushEditShortcutKey(host, .key_v);
}

fn responderCopy(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    pushEditShortcutKey(host, .key_c);
}

fn responderCut(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    pushEditShortcutKey(host, .key_x);
}

fn responderSelectAll(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    pushEditShortcutKey(host, .key_a);
}

fn msgSend6(
    recv: objc.id,
    comptime Ret: type,
    sel_name: [*:0]const u8,
    a1: anytype,
    a2: anytype,
    a3: anytype,
    a4: anytype,
    a5: anytype,
    a6: anytype,
) Ret {
    const fn_ptr: *const fn (objc.id, objc.SEL, @TypeOf(a1), @TypeOf(a2), @TypeOf(a3), @TypeOf(a4), @TypeOf(a5), @TypeOf(a6)) callconv(.c) Ret = @ptrCast(&objc.objc_msgSend);
    return fn_ptr(recv, objc.sel_registerName(sel_name), a1, a2, a3, a4, a5, a6);
}

fn ctrlByteToKeyCode(b: u8) app_api.KeyCode {
    return switch (b) {
        0x00 => .key_space,
        0x01 => .key_a,
        0x02 => .key_b,
        0x03 => .key_c,
        0x04 => .key_d,
        0x05 => .key_e,
        0x06 => .key_f,
        0x07 => .key_g,
        0x08 => .key_h,
        0x09 => .key_i,
        0x0A => .key_j,
        0x0B => .key_k,
        0x0C => .key_l,
        0x0D => .key_m,
        0x0E => .key_n,
        0x0F => .key_o,
        0x10 => .key_p,
        0x11 => .key_q,
        0x12 => .key_r,
        0x13 => .key_s,
        0x14 => .key_t,
        0x15 => .key_u,
        0x16 => .key_v,
        0x17 => .key_w,
        0x18 => .key_x,
        0x19 => .key_y,
        0x1A => .key_z,
        0x1B => .key_lbracket,
        0x1C => .key_backslash,
        0x1D => .key_rbracket,
        0x1E => .key_6,
        0x1F => .key_minus,
        else => .none,
    };
}

fn mapAsciiToKeyCode(ch: u8) app_api.KeyCode {
    const low = std.ascii.toLower(ch);
    return switch (low) {
        'a' => .key_a,
        'b' => .key_b,
        'c' => .key_c,
        'd' => .key_d,
        'e' => .key_e,
        'f' => .key_f,
        'g' => .key_g,
        'h' => .key_h,
        'i' => .key_i,
        'j' => .key_j,
        'k' => .key_k,
        'l' => .key_l,
        'm' => .key_m,
        'n' => .key_n,
        'o' => .key_o,
        'p' => .key_p,
        'q' => .key_q,
        'r' => .key_r,
        's' => .key_s,
        't' => .key_t,
        'u' => .key_u,
        'v' => .key_v,
        'w' => .key_w,
        'x' => .key_x,
        'y' => .key_y,
        'z' => .key_z,
        '0' => .key_0,
        '1' => .key_1,
        '2', '@' => .key_2,
        '3' => .key_3,
        '4' => .key_4,
        '5' => .key_5,
        '6', '^' => .key_6,
        '7' => .key_7,
        '8' => .key_8,
        '9' => .key_9,
        ' ' => .key_space,
        '[' => .key_lbracket,
        '\\' => .key_backslash,
        ']' => .key_rbracket,
        '-', '_' => .key_minus,
        '/' => .key_slash,
        else => .none,
    };
}

fn pushCtrlKeyDedup(host: *HostRuntimeState, ev: app_api.KeyEvent) void {
    const now_ns = objc.getMonotonicNs();
    const cb = ev.key.toCtrlByte() orelse 0xFF;
    if (cb != 0xFF and host.last_ctrl_byte == cb and (now_ns -| host.last_ctrl_ns) < 35 * std.time.ns_per_ms) {
        return;
    }
    const existing_count = @min(host.ctx.key_event_count, host.ctx.key_events.len);
    for (host.ctx.key_events[0..existing_count]) |kev| {
        if (kev.ctrl == ev.ctrl and kev.cmd == ev.cmd and kev.shift == ev.shift and kev.alt == ev.alt and kev.key == ev.key) {
            host.last_ctrl_byte = cb;
            host.last_ctrl_ns = now_ns;
            return;
        }
    }
    host.ctx.pushKeyEvent(ev);
    host.last_ctrl_byte = cb;
    host.last_ctrl_ns = now_ns;
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
}

fn makeCtrlKeyCommand(UIKeyCommand: objc.Class, input: [*:0]const u8, flags: usize) objc.id {
    const action_sel = objc.sel_registerName("onCtrlKeyCommand:");
    const modern_sel = objc.sel_registerName("commandWithTitle:image:action:input:modifierFlags:propertyList:");
    const ns_inp = objc.nsString(input);
    const cmd_obj: objc.id = if (objc.msgSend1(UIKeyCommand, bool, "respondsToSelector:", modern_sel))
        msgSend6(
            UIKeyCommand,
            objc.id,
            "commandWithTitle:image:action:input:modifierFlags:propertyList:",
            objc.nsString(""),
            @as(objc.id, null),
            action_sel,
            ns_inp,
            flags,
            @as(objc.id, null),
        )
    else
        objc.msgSend3(
            UIKeyCommand,
            objc.id,
            "keyCommandWithInput:modifierFlags:action:",
            ns_inp,
            flags,
            action_sel,
        );
    if (cmd_obj != null) {
        const prio_sel = objc.sel_registerName("setWantsPriorityOverSystemBehavior:");
        if (objc.msgSend1(cmd_obj, bool, "respondsToSelector:", prio_sel)) {
            objc.msgSend1(cmd_obj, void, "setWantsPriorityOverSystemBehavior:", true);
        }
    }
    return cmd_obj;
}

fn responderKeyCommands(_: objc.id, _: objc.SEL) callconv(.c) objc.id {
    const host = g_ios_host orelse return null;
    if (host.key_commands_array) |cached| return cached;

    const UIKeyCommand = objc.objc_getClass("UIKeyCommand") orelse return null;
    const NSMutableArray = objc.objc_getClass("NSMutableArray") orelse return null;
    const alloc_arr = objc.msgSend0(NSMutableArray, objc.id, "alloc") orelse return null;
    const arr = objc.msgSend1(alloc_arr, objc.id, "initWithCapacity:", @as(usize, 40)) orelse return null;

    const ctrl_inputs = [_][*:0]const u8{
        "a", "b",  "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
        "n", "o",  "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
        "[", "\\", "]", "-", "/", " ", "2", "6",
    };
    const ctrl_flag: usize = 1 << 18;
    const shift_ctrl_flag: usize = (1 << 18) | (1 << 17);

    for (ctrl_inputs) |inp| {
        if (makeCtrlKeyCommand(UIKeyCommand, inp, ctrl_flag)) |cmd_obj| {
            _ = objc.msgSend1(arr, void, "addObject:", cmd_obj);
        }
    }
    const shift_ctrl_inputs = [_][*:0]const u8{ "6", "-", "2" };
    for (shift_ctrl_inputs) |inp| {
        if (makeCtrlKeyCommand(UIKeyCommand, inp, shift_ctrl_flag)) |cmd_obj| {
            _ = objc.msgSend1(arr, void, "addObject:", cmd_obj);
        }
    }

    host.key_commands_array = arr;
    return arr;
}

fn responderCtrlKeyCommand(_: objc.id, _: objc.SEL, sender: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    if (sender == null) return;
    const ns_input = objc.msgSend0(sender, objc.id, "input") orelse return;
    const cstr_ptr = objc.msgSend0(ns_input, ?[*:0]const u8, "UTF8String") orelse return;
    const slice = std.mem.span(cstr_ptr);
    if (slice.len == 0) return;

    const mapped_key = mapAsciiToKeyCode(slice[0]);
    if (mapped_key == .none) return;

    const mods = objc.msgSend0(sender, usize, "modifierFlags");
    const shift = (mods & (1 << 17)) != 0;
    const ctrl = (mods & (1 << 18)) != 0 or true;
    const alt = (mods & (1 << 19)) != 0;
    const cmd = (mods & (1 << 20)) != 0;
    pushCtrlKeyDedup(host, .{
        .key = mapped_key,
        .shift = shift,
        .cmd = cmd,
        .alt = alt,
        .ctrl = ctrl,
    });
}

fn mapIosHidUsageToKeyCode(hid_usage: isize) app_api.KeyCode {
    return switch (hid_usage) {
        0x04 => .key_a,
        0x05 => .key_b,
        0x06 => .key_c,
        0x07 => .key_d,
        0x08 => .key_e,
        0x09 => .key_f,
        0x0A => .key_g,
        0x0B => .key_h,
        0x0C => .key_i,
        0x0D => .key_j,
        0x0E => .key_k,
        0x0F => .key_l,
        0x10 => .key_m,
        0x11 => .key_n,
        0x12 => .key_o,
        0x13 => .key_p,
        0x14 => .key_q,
        0x15 => .key_r,
        0x16 => .key_s,
        0x17 => .key_t,
        0x18 => .key_u,
        0x19 => .key_v,
        0x1A => .key_w,
        0x1B => .key_x,
        0x1C => .key_y,
        0x1D => .key_z,
        0x1E => .key_1,
        0x1F => .key_2,
        0x20 => .key_3,
        0x21 => .key_4,
        0x22 => .key_5,
        0x23 => .key_6,
        0x24 => .key_7,
        0x25 => .key_8,
        0x26 => .key_9,
        0x27 => .key_0,
        0x28 => .enter,
        0x29 => .escape,
        0x2A => .backspace,
        0x2B => .tab,
        0x2C => .key_space,
        0x2D => .key_minus,
        0x2F => .key_lbracket,
        0x30 => .key_rbracket,
        0x31 => .key_backslash,
        0x38 => .key_slash,
        0x3A => .f1,
        0x3B => .f2,
        0x3C => .f3,
        0x3D => .f4,
        0x3E => .f5,
        0x3F => .f6,
        0x40 => .f7,
        0x41 => .f8,
        0x42 => .f9,
        0x43 => .f10,
        0x44 => .f11,
        0x45 => .f12,
        0x4A => .home,
        0x4B => .page_up,
        0x4C => .delete_forward,
        0x4D => .end,
        0x4E => .page_down,
        0x4F => .right,
        0x50 => .left,
        0x51 => .down,
        0x52 => .up,
        else => .none,
    };
}

fn isNavigationOrFunctionKey(k: app_api.KeyCode) bool {
    return switch (k) {
        .left,
        .right,
        .up,
        .down,
        .home,
        .end,
        .page_up,
        .page_down,
        .escape,
        .delete_forward,
        .f1,
        .f2,
        .f3,
        .f4,
        .f5,
        .f6,
        .f7,
        .f8,
        .f9,
        .f10,
        .f11,
        .f12,
        => true,
        else => false,
    };
}

fn handlePressesBegan(self_obj: objc.id, cmd_sel: objc.SEL, super_cls_name: [*:0]const u8, presses: objc.id, event: objc.id) void {
    const host = g_ios_host orelse {
        var sup = objc.objc_super{ .receiver = self_obj, .super_class = objc.objc_getClass(super_cls_name) };
        objc.msgSendSuper2(&sup, void, cmd_sel, presses, event);
        return;
    };

    var any_unhandled = false;
    if (presses != null) {
        const arr = objc.msgSend0(presses, objc.id, "allObjects");
        const count = if (arr != null) objc.msgSend0(arr, usize, "count") else 0;
        for (0..count) |i| {
            const press = objc.msgSend1(arr, objc.id, "objectAtIndex:", i) orelse continue;
            const ui_key = objc.msgSend0(press, objc.id, "key");
            if (ui_key == null) {
                any_unhandled = true;
                continue;
            }
            const hid_usage = objc.msgSend0(ui_key, isize, "keyCode");
            const mapped_key = mapIosHidUsageToKeyCode(hid_usage);
            const mods = objc.msgSend0(ui_key, usize, "modifierFlags");
            const shift = (mods & (1 << 17)) != 0;
            const ctrl = (mods & (1 << 18)) != 0;
            const alt = (mods & (1 << 19)) != 0;
            const cmd = (mods & (1 << 20)) != 0;

            const should_handle = (mapped_key != .none) and
                ((cmd or ctrl) or isNavigationOrFunctionKey(mapped_key) or (mapped_key == .tab and shift));
            if (should_handle) {
                if (cmd and !ctrl and !alt and !shift and
                    (mapped_key == .key_v or mapped_key == .key_c or mapped_key == .key_x or mapped_key == .key_a))
                {
                    pushEditShortcutKey(host, mapped_key);
                } else if (ctrl and !cmd) {
                    pushCtrlKeyDedup(host, .{
                        .key = mapped_key,
                        .shift = shift,
                        .cmd = false,
                        .alt = alt,
                        .ctrl = true,
                    });
                } else {
                    host.ctx.pushKeyEvent(.{
                        .key = mapped_key,
                        .shift = shift,
                        .cmd = cmd,
                        .alt = alt,
                        .ctrl = ctrl,
                    });
                    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
                }
            } else {
                any_unhandled = true;
            }
        }
    } else {
        any_unhandled = true;
    }

    if (any_unhandled) {
        var sup = objc.objc_super{
            .receiver = self_obj,
            .super_class = objc.objc_getClass(super_cls_name),
        };
        objc.msgSendSuper2(&sup, void, cmd_sel, presses, event);
    }
}

fn viewPressesBegan(self_obj: objc.id, cmd_sel: objc.SEL, presses: objc.id, event: objc.id) callconv(.c) void {
    handlePressesBegan(self_obj, cmd_sel, "UIView", presses, event);
}

fn vcPressesBegan(self_obj: objc.id, cmd_sel: objc.SEL, presses: objc.id, event: objc.id) callconv(.c) void {
    handlePressesBegan(self_obj, cmd_sel, "UIViewController", presses, event);
}

fn iosWindowActionImpl(action: u32, _: f32, _: f32) callconv(.c) void {
    const host = g_ios_host orelse return;
    const mv = host.metal_view orelse return;
    if (action == app_api.PlatformContext.ActionShowSoftKeyboard) {
        _ = objc.msgSend0(mv, bool, "becomeFirstResponder");
        host.ctx.soft_keyboard_visible = true;
    } else if (action == app_api.PlatformContext.ActionHideSoftKeyboard) {
        _ = objc.msgSend0(mv, bool, "resignFirstResponder");
        host.ctx.soft_keyboard_visible = false;
    } else if (action == app_api.PlatformContext.ActionToggleSoftKeyboard) {
        if (host.ctx.soft_keyboard_visible) {
            _ = objc.msgSend0(mv, bool, "resignFirstResponder");
            host.ctx.soft_keyboard_visible = false;
        } else {
            _ = objc.msgSend0(mv, bool, "becomeFirstResponder");
            host.ctx.soft_keyboard_visible = true;
        }
    }
}

fn onKeyboardWillChangeFrame(_: objc.id, _: objc.SEL, note: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    const mv = host.metal_view orelse return;
    if (note == null) return;
    const user_info = objc.msgSend0(note, objc.id, "userInfo") orelse return;
    const frame_val = objc.msgSend1(user_info, objc.id, "objectForKey:", objc.nsString("UIKeyboardFrameEndUserInfoKey")) orelse return;
    const kb_screen_rect = objc.msgSend0(frame_val, objc.NSRect, "CGRectValue");
    const kb_local = objc.msgSend2(mv, objc.NSRect, "convertRect:fromView:", kb_screen_rect, @as(objc.id, null));
    const view_bounds = objc.msgSend0(mv, objc.NSRect, "bounds");
    const overlap_f64 = @max(0.0, (view_bounds.origin.y + view_bounds.size.height) - kb_local.origin.y);
    const max_kb_f64 = view_bounds.size.height * 0.65;
    host.keyboard_bottom_inset = @floatCast(@min(overlap_f64, max_kb_f64));
    const is_first_resp = objc.msgSend0(mv, bool, "isFirstResponder");
    host.ctx.soft_keyboard_visible = (host.keyboard_bottom_inset > 20.0) or is_first_resp;
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 4);
}

fn onKeyboardWillHide(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    host.keyboard_bottom_inset = 0.0;
    host.ctx.soft_keyboard_visible = false;
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 4);
}

fn vcSupportedOrientations(_: objc.id, _: objc.SEL) callconv(.c) usize {
    // On iPad (UIUserInterfaceIdiomPad = 1), allow all orientations (portrait, upside down, landscape left/right)
    // UIInterfaceOrientationMaskAll = (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) = 30
    if (objc.objc_getClass("UIDevice")) |UIDevice| {
        if (objc.msgSend0(UIDevice, objc.id, "currentDevice")) |dev| {
            const idiom = objc.msgSend0(dev, isize, "userInterfaceIdiom");
            if (idiom == 1) { // UIUserInterfaceIdiomPad
                return 30;
            }
        }
    }
    // On iPhone, lock to landscape (UIInterfaceOrientationMaskLandscape = (1 << 3) | (1 << 4) = 24)
    return 24;
}

fn vcShouldAutorotate(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

fn vcViewDidLayoutSubviews(_: objc.id, _: objc.SEL) callconv(.c) void {
    const host = g_ios_host orelse return;
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
}

fn viewLayoutSubviews(self_view: objc.id, _: objc.SEL) callconv(.c) void {
    const host = g_ios_host orelse return;
    const bounds = objc.msgSend0(self_view, objc.NSRect, "bounds");
    const scale_f64 = objc.msgSend0(self_view, objc.CGFloat, "contentScaleFactor");
    if (host.metal_layer) |ml| {
        _ = objc.msgSend1(ml, void, "setDrawableSize:", objc.NSSize{
            .width = bounds.size.width * scale_f64,
            .height = bounds.size.height * scale_f64,
        });
    }
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
}

fn vcPrefersStatusBarHidden(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

fn vcPrefersHomeIndicatorAutoHidden(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

fn extractFirstTouchLocation(self_view: objc.id, touches: objc.id) ?objc.NSPoint {
    const touch = objc.msgSend0(touches, objc.id, "anyObject") orelse return null;
    return objc.msgSend1(touch, objc.NSPoint, "locationInView:", self_view);
}

fn extractTwoActiveTouchLocations(self_view: objc.id, ui_event: objc.id) ?struct { p0: objc.NSPoint, p1: objc.NSPoint } {
    if (ui_event == null) return null;
    const all_touches = objc.msgSend0(ui_event, objc.id, "allTouches") orelse return null;
    if (objc.msgSend0(all_touches, usize, "count") < 2) return null;
    const arr = objc.msgSend0(all_touches, objc.id, "allObjects") orelse return null;
    const arr_count = objc.msgSend0(arr, usize, "count");
    var pts: [2]objc.NSPoint = undefined;
    var found: usize = 0;
    for (0..arr_count) |i| {
        const t = objc.msgSend1(arr, objc.id, "objectAtIndex:", i) orelse continue;
        // UITouchPhaseEnded = 3, UITouchPhaseCancelled = 4
        const phase = objc.msgSend0(t, usize, "phase");
        if (phase >= 3) continue;
        pts[found] = objc.msgSend1(t, objc.NSPoint, "locationInView:", self_view);
        found += 1;
        if (found == 2) {
            return .{ .p0 = pts[0], .p1 = pts[1] };
        }
    }
    return null;
}

fn countActiveTouches(ui_event: objc.id) usize {
    if (ui_event == null) return 0;
    const all_touches = objc.msgSend0(ui_event, objc.id, "allTouches") orelse return 0;
    const arr = objc.msgSend0(all_touches, objc.id, "allObjects") orelse return 0;
    const arr_count = objc.msgSend0(arr, usize, "count");
    var active: usize = 0;
    for (0..arr_count) |i| {
        const t = objc.msgSend1(arr, objc.id, "objectAtIndex:", i) orelse continue;
        const phase = objc.msgSend0(t, usize, "phase");
        if (phase < 3) active += 1;
    }
    return active;
}

fn viewTouchesBegan(self_view: objc.id, _: objc.SEL, touches: objc.id, ui_event: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    if (extractTwoActiveTouchLocations(self_view, ui_event)) |pair| {
        host.touch.onPinchUpdate(
            @floatCast(pair.p0.x),
            @floatCast(pair.p0.y),
            @floatCast(pair.p1.x),
            @floatCast(pair.p1.y),
            &host.ctx,
        );
        host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
        return;
    }
    if (extractFirstTouchLocation(self_view, touches)) |pt| {
        host.touch.onTouchDown(@floatCast(pt.x), @floatCast(pt.y), objc.getMonotonicNs(), &host.ctx);
        host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
    }
}

fn viewTouchesMoved(self_view: objc.id, _: objc.SEL, touches: objc.id, ui_event: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    if (extractTwoActiveTouchLocations(self_view, ui_event)) |pair| {
        host.touch.onPinchUpdate(
            @floatCast(pair.p0.x),
            @floatCast(pair.p0.y),
            @floatCast(pair.p1.x),
            @floatCast(pair.p1.y),
            &host.ctx,
        );
        host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
        return;
    }
    if (extractFirstTouchLocation(self_view, touches)) |pt| {
        host.touch.onTouchMove(@floatCast(pt.x), @floatCast(pt.y), objc.getMonotonicNs(), &host.ctx);
        host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
    }
}

fn viewTouchesEnded(self_view: objc.id, _: objc.SEL, touches: objc.id, ui_event: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    if (countActiveTouches(ui_event) > 0) {
        host.touch.prev_pinch_dist = 0;
        host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
        return;
    }
    const pt = extractFirstTouchLocation(self_view, touches);
    const x: f32 = if (pt) |p| @floatCast(p.x) else host.ctx.mouse_x;
    const y: f32 = if (pt) |p| @floatCast(p.y) else host.ctx.mouse_y;
    host.touch.onTouchUp(x, y, objc.getMonotonicNs(), &host.ctx);
    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 2);
}

fn ensureGpuAndAppInitialized(host: *HostRuntimeState) bool {
    if (host.gpu_initialized) return true;

    const mtl_device = objc.MTLCreateSystemDefaultDevice() orelse return false;
    const mtl_queue = objc.msgSend0(mtl_device, objc.id, "newCommandQueue") orelse return false;
    host.mtl_device = mtl_device;
    host.mtl_queue = mtl_queue;

    host.gr_context = skia.DirectContext.initMetal(mtl_device, mtl_queue) catch return false;
    host.gr_context.?.setResourceCacheLimit(512 * 1024 * 1024);
    host.font_mgr = skia.FontMgr.initDefault() catch return false;

    const ws_dir = bundle.ensureActiveMobileWorkspaceDir();
    var ws_z: [1024:0]u8 = @splat(0);
    const wlen = @min(ws_dir.len, ws_z.len - 1);
    @memcpy(ws_z[0..wlen], ws_dir[0..wlen]);
    ws_z[wlen] = 0;
    _ = fs_util.chdir(&ws_z);

    host.ctx = .{
        .gr_context = host.gr_context.?.ptr,
        .font_mgr = host.font_mgr.?.ptr,
        .host_get_clipboard = &iosGetClipboardImpl,
        .host_set_clipboard = &iosSetClipboardImpl,
        .host_window_action = &iosWindowActionImpl,
        .host_watchdog_ctl = &watchdog.hostWatchdogCtlImpl,
        .is_touch_mode = true,
    };
    if (objc.objc_getClass("UIScreen")) |UIScreen| {
        if (objc.msgSend0(UIScreen, objc.id, "mainScreen")) |screen| {
            const bounds = objc.msgSend0(screen, objc.NSRect, "bounds");
            const scale_f64 = objc.msgSend0(screen, objc.CGFloat, "scale");
            host.ctx.width = @floatCast(@max(1.0, bounds.size.width));
            host.ctx.height = @floatCast(@max(1.0, bounds.size.height));
            host.ctx.dpi_scale = @floatCast(@max(1.0, scale_f64));
        }
    }
    host.ctx.bindHostStores(&host.host_store, &host.host_snapshot);
    host.ctx.setInitialWorkspace(ws_dir);
    host.ctx.setActiveWorkspace(ws_dir);

    host.render_watchdog = watchdog.RenderWatchdog.init(.{ .abort_on_panic = false });
    host.render_watchdog.start();
    host.render_watchdog.registerWindow(&host.ctx, &host.host_snapshot, null, null);
    host.watchdog_started = true;

    host.mobile_wasm = wasm_sync.MobileWasmRuntime.init(std.heap.c_allocator, ws_dir);
    host.mobile_wasm.?.loadInitial(&host.ctx);
    if (!host.mobile_wasm.?.use_wasm) {
        app_init(&host.ctx);
        host.mobile_wasm.?.native_app_initialized = true;
    }
    host.gpu_initialized = true;
    return true;
}

fn setupWindowAndMetalView(host: *HostRuntimeState, target_for_display_link: objc.id, window_scene: objc.id) void {
    if (host.window != null) return;

    const UIScreen = objc.objc_getClass("UIScreen");
    const screen = if (window_scene != null)
        (objc.msgSend0(window_scene, objc.id, "screen") orelse objc.msgSend0(UIScreen, objc.id, "mainScreen"))
    else
        objc.msgSend0(UIScreen, objc.id, "mainScreen");

    const bounds = objc.msgSend0(screen, objc.NSRect, "bounds");
    const scale = objc.msgSend0(screen, objc.CGFloat, "scale");

    const UIWindow = objc.objc_getClass("UIWindow");
    const win_alloc = objc.msgSend0(UIWindow, objc.id, "alloc");
    const window = if (window_scene != null)
        objc.msgSend1(win_alloc, objc.id, "initWithWindowScene:", window_scene)
    else
        objc.msgSend1(win_alloc, objc.id, "initWithFrame:", bounds);
    if (window_scene == null) {
        _ = objc.msgSend1(window, void, "setFrame:", bounds);
    }
    host.window = window;

    const win_bounds = objc.msgSend0(window, objc.NSRect, "bounds");
    const initial_bounds = if (win_bounds.size.width > 0 and win_bounds.size.height > 0) win_bounds else bounds;

    const SkoreViewController = objc.objc_getClass("SkoreViewController");
    const vc_alloc = objc.msgSend0(SkoreViewController, objc.id, "alloc");
    const vc = objc.msgSend0(vc_alloc, objc.id, "init");

    const SkoreMetalView = objc.objc_getClass("SkoreMetalView");
    const mv_alloc = objc.msgSend0(SkoreMetalView, objc.id, "alloc");
    const metal_view = objc.msgSend1(mv_alloc, objc.id, "initWithFrame:", initial_bounds);
    // UIViewAutoresizingFlexibleWidth (1 << 1) | UIViewAutoresizingFlexibleHeight (1 << 4) = 18
    _ = objc.msgSend1(metal_view, void, "setAutoresizingMask:", @as(usize, 18));
    _ = objc.msgSend1(metal_view, void, "setContentScaleFactor:", scale);
    _ = objc.msgSend1(metal_view, void, "setMultipleTouchEnabled:", true);
    host.metal_view = metal_view;

    const metal_layer = objc.msgSend0(metal_view, objc.id, "layer");
    host.metal_layer = metal_layer;

    _ = objc.msgSend1(metal_layer, void, "setDevice:", host.mtl_device);
    _ = objc.msgSend1(metal_layer, void, "setPixelFormat:", @as(usize, 80)); // MTLPixelFormatBGRA8Unorm
    _ = objc.msgSend1(metal_layer, void, "setFramebufferOnly:", true);
    _ = objc.msgSend1(metal_layer, void, "setPresentsWithTransaction:", false);
    _ = objc.msgSend1(metal_layer, void, "setContentsScale:", scale);

    _ = objc.msgSend1(vc, void, "setView:", metal_view);
    _ = objc.msgSend1(window, void, "setRootViewController:", vc);
    _ = objc.msgSend0(window, void, "makeKeyAndVisible");

    if (host.display_link == null) {
        const CADisplayLink = objc.objc_getClass("CADisplayLink");
        const display_link = objc.msgSend2(
            CADisplayLink,
            objc.id,
            "displayLinkWithTarget:selector:",
            target_for_display_link,
            objc.sel_registerName("onDisplayLink:"),
        );
        // Negotiate 120 Hz ProMotion refresh rate on iPad Pro / iPhone Pro
        _ = objc.msgSend1(display_link, void, "setPreferredFramesPerSecond:", @as(isize, 120));
        const NSRunLoop = objc.objc_getClass("NSRunLoop");
        const main_loop = objc.msgSend0(NSRunLoop, objc.id, "mainRunLoop");
        _ = objc.msgSend2(display_link, void, "addToRunLoop:forMode:", main_loop, objc.NSDefaultRunLoopMode);
        _ = objc.msgSend2(display_link, void, "addToRunLoop:forMode:", main_loop, objc.nsString("UITrackingRunLoopMode"));
        host.display_link = display_link;
    }

    if (objc.objc_getClass("NSNotificationCenter")) |NSNotificationCenter| {
        if (objc.msgSend0(NSNotificationCenter, objc.id, "defaultCenter")) |nc| {
            _ = objc.msgSend4(
                nc,
                void,
                "addObserver:selector:name:object:",
                target_for_display_link,
                objc.sel_registerName("onKeyboardWillChangeFrame:"),
                objc.nsString("UIKeyboardWillChangeFrameNotification"),
                @as(objc.id, null),
            );
            _ = objc.msgSend4(
                nc,
                void,
                "addObserver:selector:name:object:",
                target_for_display_link,
                objc.sel_registerName("onKeyboardWillHide:"),
                objc.nsString("UIKeyboardWillHideNotification"),
                @as(objc.id, null),
            );
        }
    }

    host.redraw_frames_remaining = 3;
}

fn appDidFinishLaunching(_: objc.id, _: objc.SEL, app: objc.id, _: objc.id) callconv(.c) bool {
    const host = g_ios_host orelse return false;

    _ = objc.msgSend1(app, void, "setIdleTimerDisabled:", true);

    return ensureGpuAndAppInitialized(host);
}

fn appConfigForConnectingSceneSession(
    _: objc.id,
    _: objc.SEL,
    _: objc.id,
    connecting_session: objc.id,
    _: objc.id,
) callconv(.c) objc.id {
    const role = objc.msgSend0(connecting_session, objc.id, "role");
    const UISceneConfiguration = objc.objc_getClass("UISceneConfiguration");
    const cfg_alloc = objc.msgSend0(UISceneConfiguration, objc.id, "alloc");
    const cfg = objc.msgSend2(
        cfg_alloc,
        objc.id,
        "initWithName:sessionRole:",
        objc.nsString("Default Configuration"),
        role,
    );
    const SkoreSceneDelegate = objc.objc_getClass("SkoreSceneDelegate");
    _ = objc.msgSend1(cfg, void, "setDelegateClass:", @as(objc.id, @ptrCast(SkoreSceneDelegate)));
    return cfg;
}

fn sceneWillConnectToSession(
    self_scene_del: objc.id,
    _: objc.SEL,
    scene: objc.id,
    _: objc.id,
    _: objc.id,
) callconv(.c) void {
    const host = g_ios_host orelse return;
    if (!ensureGpuAndAppInitialized(host)) return;
    setupWindowAndMetalView(host, self_scene_del, scene);
}

fn sceneDidBecomeActive(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    host.ctx.resumeWatchdog();
    host.last_idle_poll_ns = 0;
    if (host.display_link) |dl| {
        _ = objc.msgSend1(dl, void, "setPaused:", false);
    }
    host.redraw_frames_remaining = 3;
}

fn sceneWillResignActive(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    host.ctx.pauseWatchdog();
    if (host.display_link) |dl| {
        _ = objc.msgSend1(dl, void, "setPaused:", true);
    }
    host.redraw_frames_remaining = 0;
    host.ctx.needs_continuous_redraw = false;
}

fn sceneDidDisconnect(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    if (host.display_link) |dl| {
        _ = objc.msgSend0(dl, void, "invalidate");
        host.display_link = null;
    }
}

fn appWillTerminate(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    if (host.display_link) |dl| {
        _ = objc.msgSend0(dl, void, "invalidate");
        host.display_link = null;
    }
    if (host.watchdog_started) {
        host.render_watchdog.unregisterWindow(&host.ctx);
        host.render_watchdog.deinit();
        host.watchdog_started = false;
    }
    if (host.mobile_wasm) |*mw| {
        const deinit_native = mw.native_app_initialized;
        mw.deinit();
        host.mobile_wasm = null;
        if (deinit_native and host.gpu_initialized) {
            app_deinit(&host.ctx);
        }
        host.gpu_initialized = false;
    } else if (host.gpu_initialized) {
        app_deinit(&host.ctx);
        host.gpu_initialized = false;
    }
}

fn onDisplayLinkTick(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {
    const host = g_ios_host orelse return;
    const gr_context = host.gr_context orelse return;
    const metal_view = host.metal_view orelse return;
    const metal_layer = host.metal_layer orelse return;

    const bounds = objc.msgSend0(metal_view, objc.NSRect, "bounds");
    const scale_f64 = objc.msgSend0(metal_view, objc.CGFloat, "contentScaleFactor");
    const w: f32 = @floatCast(@max(1.0, bounds.size.width));
    const h: f32 = @floatCast(@max(1.0, bounds.size.height));
    const scale: f32 = @floatCast(@max(1.0, scale_f64));

    const resized = (w != host.prev_w or h != host.prev_h or scale != host.prev_scale);
    if (resized) {
        host.prev_w = w;
        host.prev_h = h;
        host.prev_scale = scale;
        _ = objc.msgSend1(metal_layer, void, "setDrawableSize:", objc.NSSize{
            .width = bounds.size.width * scale_f64,
            .height = bounds.size.height * scale_f64,
        });
        if (host.backbuffer_surface) |old| old.deinit();
        const px_w: i32 = @intFromFloat(@round(w * scale));
        const px_h: i32 = @intFromFloat(@round(h * scale));
        host.backbuffer_surface = skia.Surface.initRenderTarget(
            gr_context,
            skia.ImageInfo.initBgra8888Premul(px_w, px_h),
            1,
        ) catch null;
        host.redraw_frames_remaining = 3;
    }

    const now_ns = objc.getMonotonicNs();
    host.touch.stepFrame(now_ns, &host.ctx);
    const waiting_for_long_press = host.touch.touch_active and !host.touch.moved_past_slop and !host.touch.multi_touch and !host.touch.long_press_fired;
    const insets = objc.msgSend0(metal_view, UIEdgeInsets, "safeAreaInsets");

    if (host.test_scenario) |scenario| {
        if (!host.scenario_triggered and host.frames_rendered == 2) {
            host.scenario_triggered = true;
            if (std.mem.eql(u8, scenario, "context_menu")) {
                host.ctx.mouse_x = w * 0.55;
                host.ctx.mouse_y = h * 0.45;
                host.ctx.right_mouse_pressed = true;
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
            } else if (std.mem.eql(u8, scenario, "keyboard")) {
                iosWindowActionImpl(app_api.PlatformContext.ActionShowSoftKeyboard, 0, 0);
                if (host.keyboard_bottom_inset < 20.0) {
                    host.keyboard_bottom_inset = if (h > 900.0) 340.0 else 190.0;
                }
                host.ctx.soft_keyboard_visible = true;
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 4);
            } else if (std.mem.eql(u8, scenario, "command_palette")) {
                host.ctx.mouse_x = w * 0.5;
                host.ctx.mouse_y = @as(f32, @floatCast(@max(0.0, insets.top))) + 22.0;
                host.ctx.mouse_pressed = true;
                host.ctx.mouse_released = true;
                host.ctx.mouse_click_count = 1;
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
            } else if (std.mem.eql(u8, scenario, "agent_panel")) {
                host.ctx.mouse_x = w - @as(f32, @floatCast(@max(0.0, insets.right))) - 24.0;
                host.ctx.mouse_y = @as(f32, @floatCast(@max(0.0, insets.top))) + 22.0;
                host.ctx.mouse_pressed = true;
                host.ctx.mouse_released = true;
                host.ctx.mouse_click_count = 1;
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
            } else if (std.mem.eql(u8, scenario, "terminal")) {
                host.keyboard_bottom_inset = 0.0;
                host.ctx.soft_keyboard_visible = false;
                host.ctx.pushKeyEvent(.{ .key = .key_j, .cmd = true });
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 32);
            }
        }
        if (host.scenario_triggered and std.mem.eql(u8, scenario, "terminal")) {
            host.keyboard_bottom_inset = 0.0;
            host.ctx.soft_keyboard_visible = false;
            if (host.frames_rendered == 4) {
                host.ctx.pushTextInput("zig run src/hello.zig");
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 24);
            } else if (host.frames_rendered == 5) {
                host.ctx.pushKeyEvent(.{ .key = .enter });
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 24);
            } else if (host.frames_rendered == 7) {
                host.ctx.pushTextInput("zig test src/hello.zig");
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 24);
            } else if (host.frames_rendered == 8) {
                host.ctx.pushKeyEvent(.{ .key = .enter });
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 24);
            } else if (host.frames_rendered == 10) {
                host.ctx.pushTextInput("zig build-exe src/hello.zig -target x86_64-windows-gnu -femit-bin=bin/zig_demo.exe");
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 24);
            } else if (host.frames_rendered == 11) {
                host.ctx.pushKeyEvent(.{ .key = .enter });
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 24);
            } else if (host.frames_rendered == 13) {
                host.ctx.pushTextInput("ls -la bin");
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 24);
            } else if (host.frames_rendered == 14) {
                host.ctx.pushKeyEvent(.{ .key = .enter });
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 32);
            }
        }
        if (host.scenario_triggered and std.mem.eql(u8, scenario, "keyboard")) {
            if (host.keyboard_bottom_inset < 20.0) {
                host.keyboard_bottom_inset = if (h > 900.0) 340.0 else 190.0;
            }
            host.ctx.soft_keyboard_visible = true;
        }
    }

    if (host.mobile_wasm) |*mw| {
        const wres = mw.pollAndCheckReload(&host.ctx);
        if (wres.deinit_native) app_deinit(&host.ctx);
        if (wres.app_reloaded or wres.plugin_updated) {
            host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
            host.ctx.force_full_redraw = true;
        }
    }

    const has_input = host.ctx.mouse_pressed or host.ctx.mouse_released or
        host.ctx.right_mouse_pressed or host.ctx.right_mouse_released or
        host.ctx.scroll_dx != 0 or host.ctx.scroll_dy != 0 or
        host.ctx.magnify_delta != 0 or
        host.ctx.text_input_len > 0 or host.ctx.key_event_count > 0 or
        host.touch.fling_active or waiting_for_long_press;
    const idle_poll_due = (now_ns -| host.last_idle_poll_ns) >= 2_000_000_000;
    if (!has_input and host.redraw_frames_remaining == 0 and !host.ctx.needs_continuous_redraw and !idle_poll_due) {
        return;
    }
    host.last_idle_poll_ns = now_ns;

    const bb = host.backbuffer_surface orelse return;
    const bb_canvas = bb.canvas();
    const save_cnt = bb_canvas.save();
    bb_canvas.scale(scale, scale);

    host.ctx.width = w;
    host.ctx.height = h;
    host.ctx.dpi_scale = scale;
    host.ctx.is_touch_mode = true;
    host.ctx.safe_area_top = @floatCast(@max(0.0, insets.top));
    host.ctx.safe_area_bottom = @max(@as(f32, @floatCast(@max(0.0, insets.bottom))), host.keyboard_bottom_inset);
    host.ctx.safe_area_left = @floatCast(@max(0.0, insets.left));
    host.ctx.safe_area_right = @floatCast(@max(0.0, insets.right));
    host.ctx.force_full_redraw = resized or (host.redraw_frames_remaining > 0);
    host.ctx.needs_continuous_redraw = host.touch.fling_active or waiting_for_long_press;
    host.ctx.canvas = bb_canvas.ptr;

    if (host.redraw_frames_remaining > 0) host.redraw_frames_remaining -= 1;

    if (host.watchdog_started) {
        host.render_watchdog.bindWindow(&host.ctx, &host.host_snapshot, null, null);
        host.ctx.beginWatchdogPhase(.pass_input);
    }
    const did_paint = if (host.mobile_wasm) |*mw|
        (if (mw.use_wasm) mw.hot.tick(&host.ctx) else app_tick(&host.ctx))
    else
        app_tick(&host.ctx);
    if (host.watchdog_started) {
        host.render_watchdog.finishTickPhase(&host.ctx);
        host.render_watchdog.unbindWindow(&host.ctx);
    }
    if (host.touch.fling_active or waiting_for_long_press) {
        host.ctx.needs_continuous_redraw = true;
    }
    host.ctx.clearFrameInput();
    bb_canvas.restoreToCount(save_cnt);

    if (did_paint) {
        var drawable_handle: ?*const anyopaque = null;
        if (skia.Surface.initMetalLayer(gr_context, metal_layer, 1, .bgra_8888, &drawable_handle)) |drawable_surface| {
            defer drawable_surface.deinit();
            const drawable_canvas = drawable_surface.canvas();
            bb.draw(drawable_canvas, 0, 0, null);
            gr_context.flushAndSubmit(false);

            if (drawable_handle) |dh| {
                const cmd_buf = objc.msgSend0(host.mtl_queue, objc.id, "commandBuffer");
                if (cmd_buf != null) {
                    _ = objc.msgSend1(cmd_buf, void, "presentDrawable:", @as(objc.id, @constCast(dh)));
                    _ = objc.msgSend0(cmd_buf, void, "commit");
                }
                objc.CFRelease(dh);
            }
        } else |_| {}

        host.frames_rendered += 1;
        if (host.max_frames) |max_f| {
            host.redraw_frames_remaining = 2;
            if (host.frames_rendered >= max_f) {
                var log_buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(
                    &log_buf,
                    "[LIGHTNING_IOS_SMOKE_OK] frames={d} width={d:.0} height={d:.0} scale={d:.1}\n",
                    .{ host.frames_rendered, w, h, scale },
                ) catch "[LIGHTNING_IOS_SMOKE_OK]\n";
                _ = write(1, msg.ptr, msg.len);
                _ = write(2, msg.ptr, msg.len);
                exit(0);
            }
        }
    }
}
