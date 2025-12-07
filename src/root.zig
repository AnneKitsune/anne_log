//! Simple library that provides logging to a file.
//! Later on, can be integrated with sentry or similar.

// A potential path of improvement would be to receive a user-provided `Writer` which would allow the logger to be used with any writer.
// Here, we'll instead focus on just handling file logging for simplicity and ease of use.

const std = @import("std");
const builtin = @import("builtin");
const File = std.fs.File;

const INFO_PREFIX = "INFO\t";
const ERR_PREFIX = "ERROR\t";

var test_wiped = false;

const FileBackend = struct {
    mutex: std.Thread.Mutex = std.Thread.Mutex{},
    file: File,

    const S = @This();
    pub fn init(opts: Log.Options) !S {
        // force truncate the first logger of a unit tests run.
        const truncate = opts.truncate or (builtin.is_test and !@atomicRmw(bool, &test_wiped, .Xchg, true, .seq_cst));

        const file = try std.fs.cwd().createFile(opts.file_path, .{ .truncate = truncate });
        errdefer file.close();

        try file.seekFromEnd(0);

        return S{
            .file = file,
        };
    }

    pub fn info(s: *S, comptime format: []const u8, args: anytype) void {
        s.mutex.lock();
        defer s.mutex.unlock();

        var write_buffer: [1024]u8 = undefined;
        var writer = s.file.writerStreaming(write_buffer[0..]);
        defer writer.end() catch {};
        writer.interface.print(INFO_PREFIX ++ format ++ "\n", args) catch return;
    }

    pub fn err(s: *S, comptime format: []const u8, args: anytype) void {
        s.mutex.lock();
        defer s.mutex.unlock();

        var write_buffer: [4096]u8 = undefined;
        var writer = s.file.writerStreaming(write_buffer[0..]);
        defer writer.end() catch {};
        writer.interface.print(ERR_PREFIX ++ format ++ "\n", args) catch return;

        if (!builtin.strip_debug_info and !builtin.target.cpu.arch.isWasm()) {
            if (std.debug.getSelfDebugInfo()) |dbg| {
                const addr = @returnAddress();
                std.debug.writeCurrentStackTrace(&writer.interface, dbg, .no_color, addr) catch return;
            } else |_| {}
        }
    }

    pub fn deinit(s: *S) void {
        s.file.close();
    }
};

const StdBackend = struct {
    mutex: std.Thread.Mutex = std.Thread.Mutex{},
    stdout: File,
    stderr: File,

    const S = @This();
    pub fn init(opts: Log.Options) !S {
        _ = opts;
        return S{
            .stdout = std.fs.File.stdout(),
            .stderr = std.fs.File.stderr(),
        };
    }

    pub fn info(s: *S, comptime format: []const u8, args: anytype) void {
        s.mutex.lock();
        defer s.mutex.unlock();

        var write_buffer: [1024]u8 = undefined;
        var writer = s.stdout.writerStreaming(write_buffer[0..]);
        defer writer.end() catch {};
        writer.interface.print(INFO_PREFIX ++ format ++ "\n", args) catch return;
    }

    pub fn err(s: *S, comptime format: []const u8, args: anytype) void {
        s.mutex.lock();
        defer s.mutex.unlock();

        var write_buffer: [4096]u8 = undefined;
        var writer = s.stderr.writerStreaming(write_buffer[0..]);
        defer writer.end() catch {};
        writer.interface.print(ERR_PREFIX ++ format ++ "\n", args) catch return;

        if (!builtin.strip_debug_info and !builtin.target.cpu.arch.isWasm()) {
            if (std.debug.getSelfDebugInfo()) |dbg| {
                const addr = @returnAddress();
                std.debug.writeCurrentStackTrace(&writer.interface, dbg, .no_color, addr) catch return;
            } else |_| {}
        }
    }

    pub fn deinit(s: *S) void {
        _ = s;
    }
};

const CustomBackend = struct {
    custom_function: *const fn (str: [:0]u8) void,

    const S = @This();
    pub fn init(opts: Log.Options) !S {
        const f = opts.custom_function orelse return error.NoCustomFunctionSpecified;
        return S{
            .custom_function = f,
        };
    }

    pub fn info(s: *S, comptime format: []const u8, args: anytype) void {
        // silently drops messages that are too long.
        var buf: [8192]u8 = undefined;
        const filled_buf = std.fmt.bufPrintZ(buf[0..], INFO_PREFIX ++ format ++ "\n", args) catch {
            return;
        };
        s.custom_function(filled_buf);
    }

    pub fn err(s: *S, comptime format: []const u8, args: anytype) void {
        var buf: [8192]u8 = undefined;
        const filled_buf = std.fmt.bufPrintZ(buf[0..], ERR_PREFIX ++ format ++ "\n", args) catch {
            return;
        };
        s.custom_function(filled_buf);
    }

    pub fn deinit(s: *S) void {
        _ = s;
    }
};

fn pickBackend() type {
    return switch (builtin.os.tag) {
        .windows, .macos => FileBackend,
        .linux => if (builtin.abi == .android) StdBackend else FileBackend,
        .ios => StdBackend,
        else => CustomBackend,
    };
}

/// The `Log` is what holds and handles the actual writing to the file.
pub const Log = struct {
    backend: pickBackend(),

    pub const Options = struct {
        file_path: []const u8 = "log.txt",
        truncate: bool = !builtin.is_test,
        buffer_size: usize = 4096,
        custom_function: ?*const fn ([:0]u8) void = null,
    };

    const S = @This();
    /// Creates a new logger.
    pub fn init(opts: Options) !S {
        return .{
            .backend = try pickBackend().init(opts),
        };
    }

    /// Returns a logging scope that can be used to print messages prepended by the provided name.
    /// Logging scopes are recursive and can be nested. When nested, they will print as `scope1/scope2/scope3`.
    pub fn scope(s: *S, name: []const u8) LogScope {
        return LogScope{
            .inner_logger = s,
            .name = name,
            .scope_prev = null,
        };
    }

    /// Prints an informational message to the log file.
    /// Can be used on a const logger, because mutation is handled internally through a mutex.
    pub fn info(s: *const S, comptime format: []const u8, args: anytype) void {
        var s2: *S = @constCast(s);
        s2.backend.info(format, args);
    }

    /// Prints an error message to the log file.
    /// Can be used on a const logger, because mutation is handled internally through a mutex.
    pub fn err(s: *const S, comptime format: []const u8, args: anytype) void {
        var s2: *S = @constCast(s);
        s2.backend.err(format, args);
    }

    pub fn deinit(s: *S) void {
        s.backend.deinit();
    }
};

/// A logging scope is a child of a logger (and potentially another logging scope) that has a name attached to it.
/// This name is added in front of the logged message.
/// This is used to help determine where a message came from without repeating the module name in every log call's string in that module.
pub const LogScope = struct {
    /// Pointer to the associated logger to this log scope.
    inner_logger: *Log,
    /// The name of this log scope. It will be appended to the list of scopes (from `scope_prev`).
    name: []const u8,
    /// The previous scope, if any. This is recursively walked to build the list of scopes we are currently in.
    scope_prev: ?*const LogScope,

    const S = @This();

    const Mode = enum {
        info,
        err,
    };

    /// Creates a new sub-scope as a child of the current scope.
    /// The parent scope must live at least as long as the child scope.
    pub fn scope(s: *const S, name: []const u8) S {
        return S{
            .inner_logger = s.inner_logger,
            .name = name,
            .scope_prev = s,
        };
    }

    fn log(s: *const S, comptime format: []const u8, args: anytype, mode: Mode) void {
        const SCOPE_BUF_SIZE = 2048;
        var scope_buf: [SCOPE_BUF_SIZE]u8 = undefined;
        var scope_buf_pos: usize = SCOPE_BUF_SIZE - 1;

        var cur_scope_ptr: ?*const S = s;
        while (cur_scope_ptr != null) {
            // prepend scope name
            if (cur_scope_ptr.?.name.len > scope_buf_pos) {
                break;
            }

            @memcpy(scope_buf[(scope_buf_pos + 1 - cur_scope_ptr.?.name.len) .. scope_buf_pos + 1], cur_scope_ptr.?.name);
            scope_buf_pos -= cur_scope_ptr.?.name.len;

            std.debug.assert(cur_scope_ptr != cur_scope_ptr.?.scope_prev); // infinite ptr loop
            cur_scope_ptr = cur_scope_ptr.?.scope_prev;

            if (cur_scope_ptr != null and scope_buf_pos >= 1) {
                scope_buf[scope_buf_pos] = '/';
                scope_buf_pos -= 1;
            }
        }
        switch (mode) {
            .info => s.inner_logger.info("{s}\t" ++ format, .{scope_buf[scope_buf_pos + 1 ..]} ++ args),
            .err => s.inner_logger.err("{s}\t" ++ format, .{scope_buf[scope_buf_pos + 1 ..]} ++ args),
        }
    }

    /// Logs an info message.
    pub fn info(s: *const S, comptime format: []const u8, args: anytype) void {
        s.log(format, args, .info);
    }

    /// Logs an error message with a backtrace when available.
    pub fn err(s: *const S, comptime format: []const u8, args: anytype) void {
        s.log(format, args, .err);
    }
};

test "compile" {
    std.testing.refAllDecls(pickBackend());
}

// TODO right now this is used only if you overwrite the code in pickBackend. we should have a way to override the backend for the custom one. can't figure out a nice way to do it at comptime without a generic.
fn customFunctionTest(str: [:0]u8) void {
    std.debug.print("{s}", .{str});
}

test "log info error" {
    var log = try Log.init(.{ .custom_function = &customFunctionTest });
    defer log.deinit();

    log.info("info 1", .{});
    log.info("info 2", .{});
    log.err("error 1", .{});
    log.err("error 2", .{});
    log.info("info 3", .{});
}

test "scoped" {
    var log = try Log.init(.{});
    defer log.deinit();

    const root_scope = log.scope("root");
    root_scope.info("abc", .{});
    const scope2 = root_scope.scope("second");
    scope2.info("def", .{});
    const scope3 = scope2.scope("another");
    scope3.err("henlouste", .{});
    scope2.info("owo", .{});
}

test "empty scope name" {
    var log = try Log.init(.{});
    const scope1 = log.scope("");
    const scope2 = scope1.scope("");
    scope2.info("Empty scopes test", .{});
}
