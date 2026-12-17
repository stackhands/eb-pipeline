//! CycloneDX SBOM generation via `eb-stack stack sbom` after a clean build
//! (parity port of `src/sbom.rs`).

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const tools = @import("tools.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const FILE = "sbom.cdx.json";

pub const StoreResult = union(enum) {
    ok: []u8,
    err: struct { code: u8, msg: []u8 },
};

pub fn store(
    a: Allocator,
    site: *const schema.Site,
    sbom: *const schema.Sbom,
    run_dir: []const u8,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !StoreResult {
    const lock = blk: {
        if (sbom.lock) |l| {
            if (l.len > 0) break :blk l;
        }
        return .{ .err = .{
            .code = eb.Exit.usage,
            .msg = try a.dupe(u8, "sbom.lock: must name the lock file when sbom is enabled"),
        } };
    };

    native_exec.mkdirAllNative(a, run_dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ run_dir, detail }),
        } };
    };

    const out_path = try std.fs.path.join(a, &.{ run_dir, FILE });
    zc.sys.unlinkat(zc.fsx.cwd, out_path, 0) catch |err| switch (err) {
        error.NotFound => {},
        else => {
            return .{ .err = .{
                .code = eb.Exit.failed,
                .msg = try std.fmt.allocPrint(a, "cannot replace {s}: {s}", .{ out_path, try eb.formatOsError(a, err) }),
            } };
        },
    };

    const log_path = try std.fs.path.join(a, &.{ run_dir, "sbom.log" });
    const log_fd = zc.sys.openat(zc.fsx.cwd, log_path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ log_path, try eb.formatOsError(a, err) }),
        } };
    };
    defer zc.sys.close(log_fd);

    const bin = tools.Tool.eb_stack.bin(site);
    const resolved = (try zc.proc.resolveExecutable(a, bin, env_map.get("PATH"))) orelse {
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "cannot run `{s} stack sbom --lock {s}`: No such file or directory (os error 2)", .{ bin, lock }),
        } };
    };

    const argv = [_][]const u8{ bin, "stack", "sbom", "--lock", lock, "--out", out_path };
    const res = zc.proc.run(a, resolved, &argv, envp, .{
        .stdout_fd = log_fd,
        .stderr_fd = log_fd,
        .timeout_ms = null,
        .exec_error = true,
    }) catch |e| {
        const detail = if (zc.sys.asError(e)) |se| try eb.formatOsError(a, se) else @errorName(e);
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "cannot run `{s} stack sbom --lock {s}`: {s}", .{ bin, lock, detail }),
        } };
    };

    const raw_code: u8 = @intCast(@min(res.term.code(), 255));
    if (raw_code != 0) {
        zc.sys.unlinkat(zc.fsx.cwd, out_path, 0) catch {};
        const exit_code: u8 = if (raw_code == eb.Exit.sigint or raw_code == eb.Exit.sigterm) raw_code else eb.Exit.failed;
        return .{ .err = .{
            .code = exit_code,
            .msg = try std.fmt.allocPrint(a, "eb-stack stack sbom --lock {s} exited {d}; its output is in {s}", .{ lock, raw_code, log_path }),
        } };
    }

    const wrote_doc = blk: {
        const st = zc.fsx.statAt(zc.fsx.cwd, out_path, true) catch break :blk false;
        break :blk st.isReg() and st.size > 0;
    };
    if (!wrote_doc) {
        zc.sys.unlinkat(zc.fsx.cwd, out_path, 0) catch {};
        return .{ .err = .{
            .code = eb.Exit.failed,
            .msg = try std.fmt.allocPrint(a, "eb-stack stack sbom --lock {s} wrote no non-empty {s}", .{ lock, out_path }),
        } };
    }

    const producer = try std.fmt.allocPrint(a, "eb-stack stack sbom --lock {s}", .{lock});
    switch (try eb.readJsonOutput(a, out_path, producer)) {
        .ok => |loaded| {
            _ = loaded;
            return .{ .ok = out_path };
        },
        .err => |msg| {
            zc.sys.unlinkat(zc.fsx.cwd, out_path, 0) catch {};
            return .{ .err = .{ .code = eb.Exit.failed, .msg = msg } };
        },
    }
}
