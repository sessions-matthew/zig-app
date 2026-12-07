//! Library builds use the OS PTY shell. Embedded editor shell runtimes are optional
//! application infrastructure and are deliberately absent from this module.
pub const is_supported = false;

pub const NativeZshSession = struct {
    pub fn spawn(_: usize, _: usize, _: ?[]const u8, _: ?[]const u8) ?*NativeZshSession {
        return null;
    }
    pub fn shutdownAndFree(_: *NativeZshSession) void {}
    pub fn notifyResize(_: *NativeZshSession, _: usize, _: usize) void {}
    pub fn pollReadFeed(_: *NativeZshSession, _: []u8) struct { len: usize, eof: bool } {
        return .{ .len = 0, .eof = true };
    }
    pub fn currentCwdSlice(_: *const NativeZshSession) []const u8 {
        return "";
    }
    pub fn hasActiveJob(_: *NativeZshSession) bool {
        return false;
    }
    pub fn isForegroundGuestRawOutput(_: *NativeZshSession) bool {
        return false;
    }
    pub fn writeInput(_: *NativeZshSession, _: []const u8) void {}
    pub fn writeRawResponse(_: *NativeZshSession, _: []const u8) void {}
};
