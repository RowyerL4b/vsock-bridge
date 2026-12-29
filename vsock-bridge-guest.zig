// vsock-bridge
// Copyright (c) 2026 Rowyer L4b (https://github.com/RowyerL4b)
// Licensed under the MIT License

const std = @import("std");
const linux = std.os.linux;
const core = @import("vsock-bridge-core.zig");

// ============================================================================
// CONFIGURATION
// ============================================================================
const LISTEN_IPV4_BYTES: [4]u8 = .{ 127, 0, 0, 1 }; // Bind strictly to guest loopback
const LISTEN_TCP_PORT: u16 = 8080;

const HOST_CID: u32 = core.VMADDR_CID_HOST; // Standard hypervisor host CID (2)
const HOST_VSOCK_PORT: u32 = 8080;

const CHUNK_SIZE: usize = 65536; // 64 KB buffer for fallback read/write
const PIPE_CAPACITY: usize = 262144; // 256 KB kernel pipe buffer for zero-copy splice
const LISTEN_BACKLOG: u31 = 128;
// ============================================================================

var server_fd_atomic = std.atomic.Value(linux.fd_t).init(-1);

fn handleClient(tcp_fd: linux.fd_t) void {
    defer _ = linux.close(tcp_fd);
    core.setTcpNoDelay(tcp_fd);

    const vsock_rc = linux.socket(core.AF_VSOCK, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (@as(isize, @bitCast(vsock_rc)) < 0) return;
    const vsock_fd: linux.fd_t = @intCast(vsock_rc);
    defer _ = linux.close(vsock_fd);

    const host_addr = core.sockaddr_vm{
        .svm_port = HOST_VSOCK_PORT,
        .svm_cid = HOST_CID,
    };

    const conn_rc = linux.connect(vsock_fd, @ptrCast(&host_addr), @sizeOf(core.sockaddr_vm));
    if (@as(isize, @bitCast(conn_rc)) < 0) return;

    const thread = std.Thread.spawn(.{}, core.pumpZeroCopy, .{ tcp_fd, vsock_fd, CHUNK_SIZE, PIPE_CAPACITY }) catch return;
    core.pumpZeroCopy(vsock_fd, tcp_fd, CHUNK_SIZE, PIPE_CAPACITY);
    thread.join();
}

pub fn main() !void {
    const srv_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (@as(isize, @bitCast(srv_rc)) < 0) return error.SocketCreateFailed;
    const server_fd: linux.fd_t = @intCast(srv_rc);

    server_fd_atomic.store(server_fd, .release);
    core.setupSignals(&server_fd_atomic);
    defer {
        const fd = server_fd_atomic.swap(-1, .acq_rel);
        if (fd >= 0) _ = linux.close(fd);
    }

    core.setReuseAddr(server_fd);

    const bind_addr = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, LISTEN_TCP_PORT),
        .addr = core.ipv4ToNetworkOrder(LISTEN_IPV4_BYTES),
    };

    if (@as(isize, @bitCast(linux.bind(server_fd, @ptrCast(&bind_addr), @sizeOf(linux.sockaddr.in)))) < 0) return error.BindFailed;
    if (@as(isize, @bitCast(linux.listen(server_fd, LISTEN_BACKLOG))) < 0) return error.ListenFailed;

    while (server_fd_atomic.load(.acquire) >= 0) {
        var client_addr: linux.sockaddr.in = undefined;
        var addr_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);

        const acc_rc = linux.accept4(server_fd, @ptrCast(&client_addr), &addr_len, linux.SOCK.CLOEXEC);
        if (@as(isize, @bitCast(acc_rc)) < 0) {
            if (server_fd_atomic.load(.acquire) < 0) break;
            continue;
        }
        const client_fd: linux.fd_t = @intCast(acc_rc);

        const t = std.Thread.spawn(.{}, handleClient, .{client_fd}) catch {
            _ = linux.close(client_fd);
            continue;
        };
        t.detach();
    }
}
