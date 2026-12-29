// vsock-bridge
// Copyright (c) 2026 Rowyer L4b (https://github.com/RowyerL4b)
// Licensed under the MIT License

const std = @import("std");
const linux = std.os.linux;

pub const AF_VSOCK: u16 = 40;
pub const VMADDR_CID_ANY: u32 = 0xFFFFFFFF;
pub const VMADDR_CID_HOST: u32 = 2;

const SPLICE_F_MOVE: u32 = 1;
const SPLICE_F_MORE: u32 = 4;

const EINTR: isize = -4;
const EINVAL: isize = -22;

pub const sockaddr_vm = extern struct {
    svm_family: u16 = AF_VSOCK,
    svm_reserved1: u16 = 0,
    svm_port: u32,
    svm_cid: u32,
    svm_zero: [4]u8 = .{ 0, 0, 0, 0 },
};

pub fn ipv4ToNetworkOrder(ip: [4]u8) u32 {
    return @bitCast(ip);
}

pub fn setTcpNoDelay(fd: linux.fd_t) void {
    const nodelay: u32 = 1;
    _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&nodelay), @sizeOf(u32));
}

pub fn setReuseAddr(fd: linux.fd_t) void {
    const optval: u32 = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&optval), @sizeOf(u32));
}

/// Installs clean shutdown handlers for SIGINT (Ctrl+C) and SIGTERM (systemd stop)
/// and ignores SIGPIPE so broken client connections never crash the daemon.
pub fn setupSignals(server_fd_ptr: *std.atomic.Value(linux.fd_t)) void {
    const State = struct {
        var srv_fd: *std.atomic.Value(linux.fd_t) = undefined;
        fn onTerm(_: i32) callconv(.c) void {
            const fd = srv_fd.swap(-1, .acq_rel);
            if (fd >= 0) _ = linux.close(fd);
        }
    };
    State.srv_fd = server_fd_ptr;

    var term_act = linux.Sigaction{
        .handler = .{ .handler = State.onTerm },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.INT, &term_act, null);
    _ = linux.sigaction(linux.SIG.TERM, &term_act, null);

    var ign_act = linux.Sigaction{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.PIPE, &ign_act, null);
}

inline fn sysSplice(fd_in: linux.fd_t, fd_out: linux.fd_t, len: usize, flags: u32) isize {
    const rc = linux.syscall6(
        .splice,
        @as(usize, @bitCast(@as(isize, fd_in))),
        0,
        @as(usize, @bitCast(@as(isize, fd_out))),
        0,
        len,
        flags,
    );
    return @bitCast(rc);
}

/// Marked noinline so the 64 KB stack buffer is only allocated if splice() returns EINVAL.
noinline fn pumpFallback(src: linux.fd_t, dst: linux.fd_t, comptime chunk_size: usize) void {
    var buf: [chunk_size]u8 = undefined;
    while (true) {
        const rc = linux.read(src, &buf, buf.len);
        const signed: isize = @bitCast(rc);
        if (signed == EINTR) continue;
        if (signed <= 0) break;
        const n: usize = @intCast(signed);

        var written: usize = 0;
        while (written < n) {
            const w_rc = linux.write(dst, buf[written..n].ptr, n - written);
            const w_signed: isize = @bitCast(w_rc);
            if (w_signed == EINTR) continue;
            if (w_signed <= 0) return;
            written += @intCast(w_signed);
        }
    }
    _ = linux.shutdown(dst, linux.SHUT.WR);
}

/// Zero-copy kernel-space forwarding via splice() with automatic fallback on EINVAL.
pub fn pumpZeroCopy(src: linux.fd_t, dst: linux.fd_t, comptime chunk_size: usize, comptime pipe_capacity: usize) void {
    var pipefd: [2]linux.fd_t = undefined;
    const p_rc = linux.pipe2(&pipefd, linux.O.CLOEXEC);
    if (@as(isize, @bitCast(p_rc)) < 0) {
        pumpFallback(src, dst, chunk_size);
        return;
    }
    defer _ = linux.close(pipefd[0]);
    defer _ = linux.close(pipefd[1]);

    // Fixed usize cast for Linux fcntl F_SETPIPE_SZ
    _ = linux.fcntl(pipefd[1], linux.F.SETPIPE_SZ, pipe_capacity);

    while (true) {
        const in_bytes = sysSplice(src, pipefd[1], chunk_size, SPLICE_F_MOVE);
        if (in_bytes == EINTR) continue;
        if (in_bytes == 0) break;
        if (in_bytes < 0) {
            if (in_bytes == EINVAL) {
                pumpFallback(src, dst, chunk_size);
                return;
            }
            break;
        }

        var remaining: usize = @intCast(in_bytes);
        while (remaining > 0) {
            // Only hint SPLICE_F_MORE if we know more chunks remain in the pipe
            const flags: u32 = if (remaining > chunk_size) (SPLICE_F_MOVE | SPLICE_F_MORE) else SPLICE_F_MOVE;
            const out_bytes = sysSplice(pipefd[0], dst, remaining, flags);
            if (out_bytes == EINTR) continue;
            if (out_bytes <= 0) return;
            remaining -= @intCast(out_bytes);
        }
    }
    _ = linux.shutdown(dst, linux.SHUT.WR);
}

// ============================================================================
// TESTS
// ============================================================================

test "ipv4ToNetworkOrder converts bytes accurately" {
    const ip = ipv4ToNetworkOrder(.{ 127, 0, 0, 1 });
    // On little-endian x86_64, 127.0.0.1 in network byte order (big-endian) is 0x0100007F
    try std.testing.expectEqual(@as(u32, 0x0100007F), ip);
}

test "pumpZeroCopy transfers multi-chunk payload intact" {
    // Create two connected socket pairs: [client <-> proxy_in] and [proxy_out <-> server]
    var pair_in: [2]linux.fd_t = undefined;
    var pair_out: [2]linux.fd_t = undefined;

    const rc1 = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair_in);
    try std.testing.expect(@as(isize, @bitCast(rc1)) == 0);
    defer _ = linux.close(pair_in[0]);
    defer _ = linux.close(pair_in[1]);

    const rc2 = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair_out);
    try std.testing.expect(@as(isize, @bitCast(rc2)) == 0);
    defer _ = linux.close(pair_out[0]);
    defer _ = linux.close(pair_out[1]);

    // Generate 200 KB of deterministic payload (simulates an image frame > 64 KB chunk size)
    const payload_size = 200 * 1024;
    var expected: [payload_size]u8 = undefined;
    for (&expected, 0..) |*byte, i| {
        byte.* = @truncate(i ^ (i >> 8));
    }

    // Spawn pumpZeroCopy in a background thread moving bytes from pair_in[1] -> pair_out[0]
    const pump_thread = try std.Thread.spawn(.{}, pumpZeroCopy, .{ pair_in[1], pair_out[0], 65536, 262144 });

    // Writer thread feeds payload into pair_in[0] and closes write half
    const writer_thread = try std.Thread.spawn(.{}, struct {
        fn writeAll(fd: linux.fd_t, data: []const u8) void {
            var offset: usize = 0;
            while (offset < data.len) {
                const w = linux.write(fd, data[offset..].ptr, data.len - offset);
                const signed: isize = @bitCast(w);
                if (signed <= 0) break;
                offset += @intCast(signed);
            }
            _ = linux.shutdown(fd, linux.SHUT.WR);
        }
    }.writeAll, .{ pair_in[0], &expected });

    // Read all forwarded bytes from pair_out[1]
    var received: [payload_size]u8 = undefined;
    var total_read: usize = 0;
    while (total_read < payload_size) {
        const r = linux.read(pair_out[1], received[total_read..].ptr, payload_size - total_read);
        const signed: isize = @bitCast(r);
        if (signed <= 0) break;
        total_read += @intCast(signed);
    }

    writer_thread.join();
    pump_thread.join();

    try std.testing.expectEqual(@as(usize, payload_size), total_read);
    try std.testing.expectEqualSlices(u8, &expected, &received);
}
