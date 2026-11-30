// Born-owned diag measurement for #159 (e2e_extra, diag branch only, never
// merged): unloaded first-reply latency baseline on the live nats socket,
// per route, with the round trip split into hops.
//
// Requester and responder share one connection and one process, so one clock
// domain makes every split exact:
//   g1 = responder-sees-request - request-start  (client write + server hop)
//   g2 = reply-published - responder-sees-request (responder processing)
//   g3 = request-returned - reply-published      (server hop + client read)
//
// Phases per socket option state:
//   S  = 100 x 10 ms quiet (the vendored timing tests' subscribe-sleep-request shape)
//   A  = 100 x 150 ms quiet (every prior segment acked, Nagle state clean)
//   B  = 100 back-to-back (steady ping-pong)
// run with the client socket's TCP_NODELAY off (the default on both routes,
// verified by getsockopt at runtime) and repeated with it set on the live
// socket (Nagle ablation). The live nats socket is found by scanning this
// process's own fds for the one whose peer is 127.0.0.1:14222.
//
// Raw in-process TCP echo control (1-byte and 23-byte pings, same phase
// shape, default options on both ends) sizes the kernel Nagle + delayed-ACK
// floor without nats in the picture. On a born leg the client side of the
// echo runs through the born reactor and the echo server's listen/accept is
// delegated to Threaded by the shim's client-only profile (allowed for this
// test in the runner's fixture allowlist).
//
// POSIX-only; skips on Windows. Prints only, never asserts on latencies.

const std = @import("std");
const builtin = @import("builtin");
const nats = @import("nats");
const utils = @import("utils.zig");
const consumer_options = @import("consumer_options");

const Io = std.Io;

const is_posix = builtin.os.tag == .linux or builtin.os.tag == .freebsd;

// std.posix 0.16 exposes setsockopt but not getsockopt/getpeername; declare
// the three directly. Stable constants on FreeBSD and Linux.
const posix_api = if (is_posix) struct {
    extern fn getpeername(fd: c_int, addr: *anyopaque, len: *c_int) c_int;
    extern fn getsockopt(fd: c_int, level: c_int, optname: c_int, val: *anyopaque, len: *c_int) c_int;
    extern fn setsockopt(fd: c_int, level: c_int, optname: c_int, val: *anyopaque, len: c_int) c_int;

    const AF_INET: u16 = 2;
    const IPPROTO_TCP: c_int = 6;
    const TCP_NODELAY: c_int = 1;

    const sockaddr_in = extern struct {
        sin_family: u16,
        sin_port: u16, // network byte order
        sin_addr: u32, // network byte order
        sin_zero: [8]u8,
    };

    fn getPeer(fd: c_int) ?sockaddr_in {
        var sa: sockaddr_in = undefined;
        var len: c_int = @sizeOf(sockaddr_in);
        if (getpeername(fd, &sa, &len) != 0) return null;
        if (sa.sin_family != AF_INET) return null;
        return sa;
    }

    fn peerPort(sa: sockaddr_in) u16 {
        return std.mem.readInt(u16, std.mem.asBytes(&sa.sin_port)[0..2], .big);
    }

    fn getTcpNodelay(fd: c_int) bool {
        var v: c_int = 0;
        var len: c_int = @sizeOf(c_int);
        if (getsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &v, &len) != 0) return false;
        return v != 0;
    }

    fn setTcpNodelay(fd: c_int, on: bool) void {
        var v: c_int = if (on) 1 else 0;
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &v, @sizeOf(c_int));
    }
} else struct {};

const NODE1_PORT: u16 = 14222;
const ITER: usize = 100;
const REQ_TIMEOUT: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } };

// Monotonic epoch for this test; every stamp is a nanosecond offset from it.
var epoch: Io.Timestamp = .{ .nanoseconds = 0 };

fn nowNs() u64 {
    const io = std.testing.io;
    return @intCast(epoch.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds);
}

fn nodelayFlag(fd: c_int) u8 {
    return @intFromBool(posix_api.getTcpNodelay(fd));
}

/// The live nats client socket to node1: the ESTABLISHED socket in this
/// process whose peer is 127.0.0.1:14222 (scanned, so no nats API change).
fn findNatsFd() ?c_int {
    var found: ?c_int = null;
    for (0..4096) |raw| {
        const fd = @as(c_int, @intCast(raw));
        const sa = posix_api.getPeer(fd) orelse continue;
        if (posix_api.peerPort(sa) != NODE1_PORT) continue;
        if (found != null) {
            std.debug.print("diag159 baseline: multiple sockets to port {d} (fd {d} and {d}); reporting the first\n", .{ NODE1_PORT, found.?, fd });
            break;
        }
        found = fd;
    }
    return found;
}

const State = struct {
    rx: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    tx: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn baselineHandler(msg: *nats.Message, conn: *nats.Connection, state: *State) void {
    defer msg.deinit();
    if (msg.reply) |reply_subject| {
        state.rx.store(nowNs(), .monotonic);
        conn.publish(reply_subject, "pong") catch return;
        state.tx.store(nowNs(), .monotonic);
    }
}

const Ctx = struct {};

fn nsLess(ctx: Ctx, a: u64, b: u64) bool {
    _ = ctx;
    return a < b;
}

fn percentile(sorted: []const u64, pct: usize) u64 {
    if (sorted.len == 0) return 0;
    const idx = @min(sorted.len - 1, (sorted.len * pct) / 100);
    return sorted[idx];
}

fn printPhase(phase: []const u8, conn: *nats.Connection, state: *State, quiet_ms: u32) void {
    const io = std.testing.io;
    var totals: [ITER]u64 = undefined;
    var valid: usize = 0;
    for (0..ITER) |i| {
        if (quiet_ms > 0) io.sleep(.fromMilliseconds(quiet_ms), .awake) catch return;
        const t0 = nowNs();
        const reply = conn.request("diag.baseline", "ping", REQ_TIMEOUT) catch |err| {
            std.debug.print("diag159 baseline: {s} i={d} FAILED {}\n", .{ phase, i, err });
            continue;
        };
        reply.deinit();
        const t1 = nowNs();
        const rx = state.rx.load(.monotonic);
        const tx = state.tx.load(.monotonic);
        std.debug.print("diag159 baseline: {s} i={d} total={d}us g1={d}us g2={d}us g3={d}us\n", .{
            phase,
            i,
            @divTrunc(t1 - t0, 1000),
            @divTrunc(rx - t0, 1000),
            @divTrunc(tx - rx, 1000),
            @divTrunc(t1 - tx, 1000),
        });
        totals[valid] = t1 - t0;
        valid += 1;
    }
    std.mem.sort(u64, totals[0..valid], Ctx{}, nsLess);
    std.debug.print("diag159 baseline: {s} summary n={d} p50={d}us p90={d}us p99={d}us max={d}us\n", .{
        phase,
        valid,
        @divTrunc(percentile(totals[0..valid], 50), 1000),
        @divTrunc(percentile(totals[0..valid], 90), 1000),
        @divTrunc(percentile(totals[0..valid], 99), 1000),
        @divTrunc(percentile(totals[0..valid], 100), 1000),
    });
}

const EchoState = struct {
    rx: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    tx: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn echoRun(server: *Io.net.Server, echo: *EchoState) void {
    const io = std.testing.io;
    var client = server.accept(io) catch return;
    defer client.close(io);
    const sfd = client.socket.handle;
    std.debug.print("diag159 baseline: raw server-fd={d} server_nodelay={d}\n", .{ sfd, nodelayFlag(sfd) });
    var rbuf: [64]u8 = undefined;
    var reader = client.reader(io, &rbuf);
    var wbuf: [64]u8 = undefined;
    var writer = client.writer(io, &wbuf);
    while (true) {
        const n = reader.interface.readSliceShort(&rbuf) catch return;
        if (n == 0) return;
        echo.rx.store(nowNs(), .monotonic);
        writer.interface.writeAll(rbuf[0..n]) catch return;
        writer.interface.flush() catch return;
        echo.tx.store(nowNs(), .monotonic);
    }
}

/// In-process TCP echo with default socket options on both ends: the kernel
/// Nagle + delayed-ACK floor for 1-byte and small-segment pings.
fn rawEchoControl(route: []const u8) !void {
    const io = std.testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const port = Io.net.IpAddress.getPort(server.socket.address);
    std.debug.print("diag159 baseline: raw control (route={s}) listening on port {d}\n", .{ route, port });

    var echo: EchoState = .{};
    var group: Io.Group = .init;
    Io.Group.async(&group, io, echoRun, .{ &server, &echo });
    defer Io.Group.cancel(&group, io);
    io.sleep(.fromMilliseconds(50), .awake) catch return;

    const client_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(port) };
    var client = try client_addr.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const cfd = client.socket.handle;
    std.debug.print("diag159 baseline: raw client-fd={d} client_nodelay={d}\n", .{ cfd, nodelayFlag(cfd) });

    var wbuf: [64]u8 = undefined;
    var writer = client.writer(io, &wbuf);
    var rbuf: [1]u8 = undefined;
    var reader = client.reader(io, &rbuf);
    const payload1: []const u8 = "Y";
    const payload2: []const u8 = "diag.baseline-echo-ping"; // 23 bytes, one segment, like a nats PUBLISH

    const RawPhase = struct { name: []const u8, data: []const u8, quiet_ms: u32 };
    const phases: [6]RawPhase = .{
        .{ .name = "S1", .data = payload1, .quiet_ms = 10 },
        .{ .name = "A1", .data = payload1, .quiet_ms = 150 },
        .{ .name = "B1", .data = payload1, .quiet_ms = 0 },
        .{ .name = "S2", .data = payload2, .quiet_ms = 10 },
        .{ .name = "A2", .data = payload2, .quiet_ms = 150 },
        .{ .name = "B2", .data = payload2, .quiet_ms = 0 },
    };
    for (phases) |ph| {
        var totals: [ITER]u64 = undefined;
        var valid: usize = 0;
        for (0..ITER) |i| {
            if (ph.quiet_ms > 0) io.sleep(.fromMilliseconds(ph.quiet_ms), .awake) catch return;
            const t0 = nowNs();
            writer.interface.writeAll(ph.data) catch return;
            writer.interface.flush() catch return;
            var got: usize = 0;
            while (got < ph.data.len) {
                const n = reader.interface.readSliceShort(&rbuf) catch return;
                if (n == 0) return error.EndOfStream;
                got += n;
            }
            const t1 = nowNs();
            const rx = echo.rx.load(.monotonic);
            const tx = echo.tx.load(.monotonic);
            std.debug.print("diag159 baseline: raw {s} i={d} len={d} total={d}us g1={d}us g2={d}us g3={d}us\n", .{
                ph.name,
                i,
                ph.data.len,
                @divTrunc(t1 - t0, 1000),
                @divTrunc(rx - t0, 1000),
                @divTrunc(tx - rx, 1000),
                @divTrunc(t1 - tx, 1000),
            });
            totals[valid] = t1 - t0;
            valid += 1;
        }
        std.mem.sort(u64, totals[0..valid], Ctx{}, nsLess);
        std.debug.print("diag159 baseline: raw {s} summary n={d} p50={d}us p90={d}us p99={d}us max={d}us\n", .{
            ph.name,
            valid,
            @divTrunc(percentile(totals[0..valid], 50), 1000),
            @divTrunc(percentile(totals[0..valid], 90), 1000),
            @divTrunc(percentile(totals[0..valid], 99), 1000),
            @divTrunc(percentile(totals[0..valid], 100), 1000),
        });
    }
}

test "diag159 baseline first reply latency" {
    if (comptime !is_posix) return error.SkipZigTest;

    const io = std.testing.io;
    epoch = Io.Timestamp.now(io, .awake);
    const route = if (consumer_options.born_network) "born" else "threaded";
    std.debug.print("diag159 baseline: leg-start route={s}\n", .{route});

    const conn = try utils.createDefaultConnection(io);
    defer utils.closeConnection(conn);

    const fd = findNatsFd() orelse {
        std.debug.print("diag159 baseline: no socket to port {d} found; aborting measurement\n", .{NODE1_PORT});
        return;
    };
    std.debug.print("diag159 baseline: nats-fd={d} tcp_nodelay={d}\n", .{ fd, nodelayFlag(fd) });

    const state = std.heap.page_allocator.create(State) catch return;
    defer std.heap.page_allocator.destroy(state);
    const sub = try conn.subscribe("diag.baseline", baselineHandler, .{ conn, state });
    defer sub.deinit();
    io.sleep(.fromMilliseconds(50), .awake) catch return;

    // Warmup: the first request after connect+subscribe, the exact condition
    // of the original ~35 ms observation.
    {
        const t0 = nowNs();
        const reply = conn.request("diag.baseline", "ping", REQ_TIMEOUT) catch |err| {
            std.debug.print("diag159 baseline: warmup FAILED {}\n", .{err});
            return;
        };
        reply.deinit();
        const t1 = nowNs();
        const rx = state.rx.load(.monotonic);
        const tx = state.tx.load(.monotonic);
        std.debug.print("diag159 baseline: warmup total={d}us g1={d}us g2={d}us g3={d}us\n", .{
            @divTrunc(t1 - t0, 1000),
            @divTrunc(rx - t0, 1000),
            @divTrunc(tx - rx, 1000),
            @divTrunc(t1 - tx, 1000),
        });
    }

    printPhase("S", conn, state, 10);
    printPhase("A", conn, state, 150);
    printPhase("B", conn, state, 0);

    // Nagle ablation: TCP_NODELAY on the live client socket, then repeat.
    // If S/A collapse, the hold is Nagle-related (client or server side); if
    // they persist, the hold is not Nagle.
    posix_api.setTcpNodelay(fd, true);
    std.debug.print("diag159 baseline: nats-fd={d} tcp_nodelay={d} (set)\n", .{ fd, nodelayFlag(fd) });
    printPhase("S2", conn, state, 10);
    printPhase("A2", conn, state, 150);
    printPhase("B2", conn, state, 0);
    posix_api.setTcpNodelay(fd, false);

    rawEchoControl(route) catch |err| {
        std.debug.print("diag159 baseline: raw control FAILED {}\n", .{err});
    };
    std.debug.print("diag159 baseline: leg-end route={s}\n", .{route});
}
