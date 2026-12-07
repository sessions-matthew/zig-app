//! Platform abstraction module: C-ABI plugin boundary, Host `StateStore` (`useState` + scopes),
//! Reload-Boundary JSON `SnapshotBuffer`, dynamic library hot-reloader, and macOS Metal window host.

const builtin = @import("builtin");

pub const is_wasm = builtin.cpu.arch.isWasm();
pub const is_wasi = (builtin.os.tag == .wasi);
pub const is_emscripten = (builtin.os.tag == .emscripten);
pub const is_wasm_guest = is_wasi;
pub const is_ios = (builtin.os.tag == .ios);
pub const is_android = (builtin.os.tag == .linux) and (builtin.abi == .android or builtin.abi == .androideabi);

pub const ring_queue = @import("ring_queue.zig");
pub const wasm_vm = @import("wasm_vm.zig");
pub const wasm_protocol = @import("wasm_protocol.zig");
pub const wasi_host = @import("wasi_host.zig");
pub const wasm_plugin_host = @import("wasm_plugin_host.zig");
pub const hot_wasm = if (!is_wasm_guest) @import("hot_wasm.zig") else struct {};
pub const wasm_sync = if (!is_wasm) @import("wasm_sync.zig") else struct {};

pub const state_store = @import("state_store.zig");
pub const app_api = @import("app_api.zig");
pub const native_host = @import("native_host.zig");
pub const HeadlessNativeBackend = native_host.HeadlessNativeBackend;
pub const plugin_abi = @import("plugin_abi.zig");
pub const plugin_sdk = @import("plugin_sdk.zig");
pub const lsp_client = @import("lsp_client.zig");
pub const posix_poller = @import("posix_poller.zig");
pub const async_task = @import("async_task.zig");
pub const async_stream = @import("async_stream.zig");
pub const http_fetch = @import("http_fetch.zig");
pub const agent_pkg = @import("agent_pkg.zig");
pub const linux_syscalls = @import("linux_syscalls.zig");
pub const linux_arm64_vm = @import("linux_arm64_vm.zig");
pub const fs_util = @import("fs_util.zig");
pub const bundle = @import("bundle.zig");
pub const hot_dylib = @import("hot_dylib.zig");
pub const touch_gesture = @import("touch_gesture.zig");
pub const TouchGestureRecognizer = touch_gesture.TouchGestureRecognizer;
pub const objc = @import("macos/objc.zig");
pub const macos_native_widgets = if (builtin.os.tag == .macos) @import("macos/native_widgets.zig") else struct {};
pub const metal_window = if (builtin.os.tag == .macos) @import("macos/metal_window.zig") else struct {};
pub const uikit_window = if (is_ios) @import("ios/uikit_window.zig") else struct {};
pub const win32_window = if (builtin.os.tag == .windows) @import("windows/win32_window.zig") else struct {};
pub const android_window = if (is_android) @import("android/android_window.zig") else struct {};
pub const linux_window = if (builtin.os.tag == .linux and !is_android) @import("linux/linux_window.zig") else struct {};
pub const web_window = if (is_emscripten) @import("web/web_window.zig") else struct {};
pub const window_host = if (is_android)
    android_window
else if (is_ios)
    uikit_window
else if (is_emscripten)
    web_window
else if (builtin.os.tag == .windows)
    win32_window
else if (builtin.os.tag == .linux)
    linux_window
else if (builtin.os.tag == .macos)
    metal_window
else
    struct {};
pub const profiler = @import("profiler.zig");
pub const watchdog = @import("watchdog.zig");
pub const RenderWatchdog = watchdog.RenderWatchdog;

pub const StateStore = state_store.StateStore;
pub const StateEntry = state_store.StateEntry;
pub const SnapshotBuffer = state_store.SnapshotBuffer;
pub const InlineString = state_store.InlineString;
pub const computeTypeHash = state_store.computeTypeHash;
pub const cleanJsonc = fs_util.cleanJsonc;
pub const writeSliceToDiskAtomic = fs_util.writeSliceToDiskAtomic;
pub const SubprocessPoller = posix_poller.SubprocessPoller;
pub const AsyncTask = async_task.AsyncTask;
pub const AsyncCommandStream = async_stream.AsyncCommandStream;
pub const StreamWriter = async_stream.StreamWriter;
pub const lsp = lsp_client;

pub const PlatformContext = app_api.PlatformContext;
pub const ClipboardImage = app_api.ClipboardImage;
pub const setTestClipboardImage = app_api.setTestClipboardImage;
pub const setTestPickedFolder = app_api.setTestPickedFolder;
pub const setTestPickedFile = app_api.setTestPickedFile;
pub const setTestSavedFile = app_api.setTestSavedFile;
pub const enableTestNewWindowCapture = app_api.enableTestNewWindowCapture;
pub const getTestNewWindowCount = app_api.getTestNewWindowCount;
pub const getLastTestNewWindowWorkspace = app_api.getLastTestNewWindowWorkspace;
pub const detectImageMimeFromPath = app_api.detectImageMimeFromPath;
pub const CursorShape = app_api.CursorShape;
pub const KeyCode = app_api.KeyCode;
pub const KeyEvent = app_api.KeyEvent;
pub const AppInitFn = app_api.AppInitFn;
pub const AppBeforeReloadFn = app_api.AppBeforeReloadFn;
pub const AppOnReloadFn = app_api.AppOnReloadFn;
pub const AppTickFn = app_api.AppTickFn;
pub const AppDeinitFn = app_api.AppDeinitFn;
pub const HotDylib = hot_dylib.HotDylib;

test {
    _ = state_store;
    _ = app_api;
    _ = native_host;
    _ = plugin_abi;
    _ = plugin_sdk;
    _ = lsp_client;
    _ = posix_poller;
    _ = async_task;
    _ = async_stream;
    _ = http_fetch;
    _ = agent_pkg;
    _ = linux_syscalls;
    _ = linux_arm64_vm;
    _ = fs_util;
    _ = bundle;
    _ = profiler;
    _ = watchdog;
    _ = touch_gesture;
    _ = ring_queue;
    _ = wasm_vm;
    _ = wasm_protocol;
    _ = wasi_host;
    _ = wasm_plugin_host;
    _ = hot_dylib;
    if (!is_wasm_guest) {
        _ = hot_wasm;
    }
    if (!is_wasm) {
        _ = wasm_sync;
    }
    if (builtin.os.tag == .linux and !is_android) {
        _ = @import("linux/wayland_client.zig");
    }
    if (builtin.os.tag == .macos) {
        _ = @import("macos/native_widgets.zig");
    }
}
