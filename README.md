# vsock-bridge

Ultra-lightweight, zero-dependency bidirectional TCP ↔ `AF_VSOCK` bridge written in **Zig 0.17.1** using direct Linux kernel syscalls (`std.os.linux`).

Designed for air-gapped or strictly isolated virtual machines (such as autonomous LLM agent sandboxes in QEMU/KVM) that need high-throughput, low-latency access to a local service running on the hypervisor host (e.g., `llama.cpp`, Ollama, or media frame ingestion) **without creating a shared IP network or exposing host interfaces**.

## Architecture

```text
[ Isolated Guest VM ]                                      [ Hypervisor Host ]
+-----------------------------------+                      +-----------------------------------+

| Autonomous Agent / Client         |                      | llama-server / Local API          |
|   └─> http://127.0.0.1:8080       |                      |   └─> Listening on 127.0.0.1:8080 |
|         │                         |                      |               ▲                   |
|         ▼                         |                      |               │                   |
| [ vsock-bridge-guest ]            |   virtio-vsock bus   | [ vsock-bridge-host ]             |
|   └─> AF_VSOCK (CID 2, Port 8080) ├─────────────────────>┤   └─> AF_VSOCK (CID_ANY:8080)     |
+-----------------------------------+    (No IP network)   +-----------------------------------+
```

## Repository Structure

```text
vsock-bridge/
├── .gitignore
├── build.zig
├── vsock-bridge-core.zig
├── vsock-bridge-host.zig
├── vsock-bridge-guest.zig
├── systemd/
│   ├── vsock-bridge-host.service
│   └── vsock-bridge-guest.service
├── LICENSE
└── README.md
```

## Features

* **Zero Dependencies (`x86_64-linux-none`):** Compiles directly against Linux syscalls without `libc` or `musl`. Produces standalone static binaries (~150–250 KB) with minimal RAM footprint (~1–2 MB).
* **Kernel-Space Zero-Copy (`splice`):** Uses `splice()` with a 256 KB kernel pipe buffer (`F_SETPIPE_SZ`) to move image/video payloads between descriptors without copying data into userspace. Automatically falls back to a 64 KB `read`/`write` loop if the underlying `vsock` transport returns `EINVAL`.
* **Low-Latency Token Streaming:** Enables `TCP_NODELAY` on TCP sockets to prevent Nagle's algorithm from delaying small SSE/token chunks.
* **Strict Network Isolation:** Eliminates the need for host-guest IP bridges (`virbr`) or complex firewall rules to prevent sandboxed workloads from reaching host services or bypassing VPN gateways.

## Configuration

All network parameters are located in the `CONFIGURATION` block at the top of `vsock-bridge-host.zig` and `vsock-bridge-guest.zig`:

* `VSOCK_LISTEN_PORT` / `HOST_VSOCK_PORT` — `AF_VSOCK` port used over the hypervisor bus (default: `8080`).
* `TARGET_IPV4_BYTES` / `TARGET_TCP_PORT` — Host service endpoint (default: `127.0.0.1:8080`).
* `LISTEN_IPV4_BYTES` / `LISTEN_TCP_PORT` — Guest local loopback endpoint (default: `127.0.0.1:8080`).

## Build & Test

Requires **Zig 0.17.1** (or compatible).

```bash
git clone https://github.com/RowyerL4b/vsock-bridge
cd vsock-bridge

# Run unit and kernel splice() tests
zig build test

# Build both host and guest static binaries (ReleaseFast, stripped)
zig build
```

Compiled binaries will be placed in `zig-out/bin/`:
* `zig-out/bin/vsock-bridge-host`
* `zig-out/bin/vsock-bridge-guest`

## Hypervisor Setup (QEMU/KVM)

1. Ensure the `vhost_vsock` kernel module is loaded on the host:
   ```bash
   sudo modprobe vhost_vsock
   ```
2. Attach a `virtio-vsock` device to your VM in `virt-manager` (**Add Hardware → Vsock → Auto CID**) or add the following to your libvirt domain XML under `<devices>`:
   ```xml
   <vsock model='virtio'>
     <cid auto='yes'/>
   </vsock>
   ```

## Installation & Systemd Autostart

### 1. Hypervisor Host
```bash
sudo cp zig-out/bin/vsock-bridge-host /usr/local/bin/
sudo cp systemd/vsock-bridge-host.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now vsock-bridge-host.service
```

*(Note: Make sure your local backend, such as `llama-server`, is bound strictly to `127.0.0.1:8080` so it is not exposed to external networks).*

### 2. Isolated Guest VM
Copy `zig-out/bin/vsock-bridge-guest` and `systemd/vsock-bridge-guest.service` into the guest VM, then run:
```bash
sudo cp vsock-bridge-guest /usr/local/bin/
sudo cp vsock-bridge-guest.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now vsock-bridge-guest.service
```

Your guest application can now send requests to `http://127.0.0.1:8080` as if the service were running locally.

### Quick End-to-End Verification
1. Start a temporary HTTP server bound strictly to loopback on the host:
   ```bash
   python3 -m http.server 8080 --bind 127.0.0.1
   ```
2. Query loopback from inside the isolated guest VM:
   ```bash
   curl -i http://127.0.0.1:8080
   ```
   If an `HTTP/1.0 200 OK` response is returned while host IP addresses remain unreachable, the bridge is working properly.

## License

Copyright (c) 2026 [Rowyer L4b](https://github.com/RowyerL4b). Licensed under the [MIT License](LICENSE).
