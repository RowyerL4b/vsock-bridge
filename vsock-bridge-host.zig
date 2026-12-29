// vsock-bridge
// Copyright (c) 2026 Rowyer L4b (https://github.com/RowyerL4b)
// Licensed under the MIT License

const std = @import("std");
const linux = std.os.linux;
const core = @import("vsock-bridge-core.zig");

// ============================================================================
// CONFIGURATION
// ============================================================================
const VSOCK_LISTEN_PORT: u32 = 8080;
const TARGET_IPV4_BYTES: [4]u8 = .{ 127, 0, 0, 1 }; // Localhost (llama.cpp server)
const TARGET_TCP_PORT: u16 = 8080;

const CHUNK_SIZE: usize = 65536; // 64 KB buffer for fallback read/write
const PIPE_CAPACITY: usize = 262144; // 256 KB kernel pipe buffer for zero-copy splice
const LISTEN_BACKLOG: u31 = 128;
// ============================================================================

var server_fd_atomic = std.atomic.Value(linux.fd_t).init(-1);

fn handleClient(vsock_fd: linux.fd_t) void {
    defer _ = linux.close(vsock_fd);

    const tcp_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (@as(isize, @bitCast(tcp_rc)) < 0) return;
    const tcp_fd: linux.fd_t = @intCast(tcp_rc);
    defer _ = linux.close(tcp_fd);

    core.setTcpNoDelay(tcp_fd);

    const target = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, TARGET_TCP_PORT),
        .addr = core.ipv4ToNetworkOrder(TARGET_IPV4_BYTES),
    };

    const conn_rc = linux.connect(tcp_fd, @ptrCast(&target), @sizeOf(linux.sockaddr.in));
    if (@as(isize, @bitCast(conn_rc)) < 0) return;

    const thread = std.Thread.spawn(.{}, core.pumpZeroCopy, .{ vsock_fd, tcp_fd, CHUNK_SIZE, PIPE_CAPACITY }) catch return;
    core.pumpZeroCopy(tcp_fd, vsock_fd, CHUNK_SIZE, PIPE_CAPACITY);
    thread.join();
}

pub fn main() !void {
    const srv_rc = linux.socket(core.AF_VSOCK, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (@as(isize, @bitCast(srv_rc)) < 0) return error.SocketCreateFailed;
    const server_fd: linux.fd_t = @intCast(srv_rc);

    server_fd_atomic.store(server_fd, .release);
    core.setupSignals(&server_fd_atomic);
    defer {
        const fd = server_fd_atomic.swap(-1, .acq_rel);
        if (fd >= 0) _ = linux.close(fd);
    }

    const bind_addr = core.sockaddr_vm{
        .svm_port = VSOCK_LISTEN_PORT,
        .svm_cid = core.VMADDR_CID_ANY,
    };

    if (@as(isize, @bitCast(linux.bind(server_fd, @ptrCast(&bind_addr), @sizeOf(core.sockaddr_vm)))) < 0) return error.BindFailed;
    if (@as(isize, @bitCast(linux.listen(server_fd, LISTEN_BACKLOG))) < 0) return error.ListenFailed;

    while (server_fd_atomic.load(.acquire) >= 0) {
        var client_addr: core.sockaddr_vm = undefined;
        var addr_len: linux.socklen_t = @sizeOf(core.sockaddr_vm);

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
