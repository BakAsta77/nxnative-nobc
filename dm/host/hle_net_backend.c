// Network-mode nn::socket transport: the guest's BSD socket calls on real Darwin IPv4 TCP/UDP sockets (net_socket.h). Off by default.
// DM_NETWORK=lan turns on on-link LAN-isolated IPv4 sockets: IP_TTL=1, off-subnet destinations fail with ENETUNREACH, egress is pinned to the peer's interface (IP_PKTINFO /
// IP_BOUND_IF), inbound UDP datagrams and accepted TCP connections are admitted on interface/endpoints, and UDP broadcasts transmit a real IPv4 broadcast on the LAN interface
// (preserving Mac–Switch LAN play) while also fanning out unicast copies to discovered/manual peers via optional LAN hooks (dm_net_set_lan_hooks, tolerating unentitled iOS
// broadcast refusal). DM_NETWORK=online enables unrestricted IPv4 sockets without the on-link firewall or LAN discovery.
// ABI references: Atmosphere-NX socket_types.hpp / socket_errno.hpp; switchbrew/libnx socket.c. Horizon uses the BSD sockaddr (u8 length, u8 family), Linux errno numbers
// (nn::socket::Errno: EAGAIN 11, as Mario Kart 8 Deluxe's receive loop compares it), O_NONBLOCK 0x800, SOCK_NONBLOCK 0x20000000 and FreeBSD option numbers, some of which Darwin
// numbers differently (SO_NOSIGPIPE is 0x800 on Horizon, 0x1022 here). Guest structures are always copied field by field, never cast to Darwin's.
// Name resolution (hle_net_resolve.c), TLS (hle_ssl_apple.m, via dm_net_dup_native and dm_net_close_generation), LDN (hle_ldn.c) and the online services live in their own files.
#include "hle.h"
#include "hle_net.h"
#include "net_socket.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <limits.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

// A blocking call waits in slices of this length, so a Close on another thread ends it with EBADF within one slice even when the socket gives no wakeup (UDP)
enum { NET_SLOTS = DM_NET_FD_END - DM_NET_FD_BASE, NX_NONBLOCK = 0x800, NX_SOCK_NONBLOCK = 0x20000000, NX_SOCK_CLOEXEC = 0x10000000, NET_SLICE_MS = 100 };
enum { NX_MSG_OOB = 1, NX_MSG_PEEK = 2, NX_MSG_DONTROUTE = 4, NX_MSG_WAITALL = 0x40, NX_MSG_DONTWAIT = 0x80, NX_MSG_NOSIGNAL = 0x20000 };
enum { NET_EVENT = 0x10, NET_UDP_MAX = 65507, NET_DROP_BATCH = 16 };
typedef struct { uint8_t len, family; uint16_t port; uint32_t address; uint8_t zero[8]; } nx_addr;
typedef struct { int64_t sec, usec; } nx_timeval;
typedef struct { int32_t fd; int16_t events, revents; } nx_pollfd;
_Static_assert(sizeof(nx_addr) == 16, "Horizon sockaddr_in");
_Static_assert(sizeof(nx_pollfd) == 8, "Horizon pollfd");

typedef enum { NET_UNCONNECTED, NET_NATIVE_PEER, NET_BROADCAST_PEER, NET_RELAY_PEER } net_connection;
typedef struct relay_rx relay_rx;   // relay guest-UDP receive queue node (defined with the relay core below)
// The native descriptor stays open while a guest slot is used. A call borrows a duplicate under the lock, so a Close on another thread never closes a descriptor that is in use,
// and the slot's generation tells a waiter that its socket was closed (or the slot reused) while it waited.
// type is the socket's (1 stream, 2 datagram) or NET_EVENT for an event descriptor (dm_net_eventfd below): native is then the read end of a local socket pair, peer its write
// end, and count / efd_flags the counter and its Horizon flags.
typedef struct {
    int native, used, nonblock, type, peer, efd_flags;
    uint64_t generation, count;
    int64_t send_ms, recv_ms;
    int broadcast, dontroute, ttl, connecting, connect_error;
    net_connection connection;
    uint32_t bound_addr, conn_addr;
    uint16_t conn_port;
    unsigned scope;   // the interface IP_BOUND_IF pins in LAN mode, 0 for none
    int listener;
    int relay, reuse;   // virtual UDP socket in DM_NETWORK=relay: native/peer are a wakeup socketpair, datagrams queue in rx_*
    int shutdown_rd, shutdown_wr;
    uint16_t bound_port;   // host order, relay slots only
    relay_rx *rx_head, *rx_tail;
    int rx_count;
    int linger_on, linger_secs;   // SO_LINGER shadow for relay sockets (native sockets keep the kernel's)
    int no_offload;   // SO_NO_OFFLOAD (0x4000) | SO_NO_DDP (0x8000) as set: FreeBSD's offload hints, which macOS does not have (dm_net_sockopt)
} net_slot;
typedef struct { int fd, slot, nonblock, type, relay; uint64_t generation; int64_t send_ms, recv_ms; } net_ref;
static net_slot g_net[NET_SLOTS];
static pthread_mutex_t g_net_lock = PTHREAD_MUTEX_INITIALIZER;

static _Atomic int g_net_mode;   // written once by net_read_mode, read by relay/supervisor threads
static int relay_start_internal_reserved(int reserved);
static int relay_start_internal(void) { return relay_start_internal_reserved(0); }
// Background starter: retries with backoff until the relay socket is published, so a
// resolve/connect/thread failure (or a restart whose starter spawn was the only
// attempt) no longer leaves the relay down until some later guest socket call.
// Concurrent starters serialize on g_relay_starting; a loser sees the published
// socket on its next attempt and exits. `reserved` means relay_restart already
// claimed g_relay_starting for this thread's first attempt.
static void *relay_starter_thread(void *raw) {
    int reserved = (int)(intptr_t)raw;
    unsigned wait_ms = 3000;
    for (;;) {
        if (!relay_start_internal_reserved(reserved)) return NULL;
        reserved = 0;
        if (g_net_mode != DM_NET_RELAY) return NULL;   // LANywhere has its own supervisor loop
        poll(NULL, 0, (int)wait_ms);
        if (wait_ms < 30000) wait_ms *= 2;
    }
}
static _Atomic int g_net_known;
static pthread_once_t g_net_once = PTHREAD_ONCE_INIT;
static _Atomic(const dm_lan_hooks_t *) g_lan_hooks;
static _Atomic(dm_ldn_peers_fn) g_ldn_peers;

void dm_net_set_lan_hooks(const dm_lan_hooks_t *hooks) {
    atomic_store_explicit(&g_lan_hooks, hooks, memory_order_release);
}
void dm_net_set_ldn_peers(dm_ldn_peers_fn fn) {
    atomic_store_explicit(&g_ldn_peers, fn, memory_order_release);
}
static const dm_lan_hooks_t *net_lan_hooks(void) {
    return atomic_load_explicit(&g_lan_hooks, memory_order_acquire);
}
static void net_read_mode(void) {
    const char *s = getenv("DM_NETWORK");
    if (s && !strcmp(s, "lan")) g_net_mode = DM_NET_LAN;
    else if (s && !strcmp(s, "internet")) g_net_mode = DM_NET_INTERNET;
    else if (s && !strcmp(s, "relay")) g_net_mode = DM_NET_RELAY;
    else if (s && !strcmp(s, "lanywhere")) g_net_mode = DM_NET_LANYWHERE;
    else if (s && !strcmp(s, "online")) g_net_mode = DM_NET_ONLINE;
    else g_net_mode = DM_NET_OFF;
    if (g_net_mode == DM_NET_LAN || g_net_mode == DM_NET_INTERNET) {
        const dm_lan_hooks_t *h = net_lan_hooks();
        if (h && h->start) h->start();
    }
    atomic_store_explicit(&g_net_known, 1, memory_order_release);
    if (g_net_mode == DM_NET_RELAY || g_net_mode == DM_NET_LANYWHERE) {
        // Register before the game scans, but never resolve/connect inside the mode once:
        // a slow DNS answer would stall every dm_net_mode() caller behind it. Socket and
        // ipconfig calls retry dm_relay_start() themselves if this thread cannot start.
        pthread_t th;
        if (!pthread_create(&th, NULL, relay_starter_thread, NULL)) pthread_detach(th);   // retries inside; guest calls also retry if the spawn itself fails
    }
}
dm_net_mode_t dm_net_mode(void) {
    if (atomic_load_explicit(&g_net_known, memory_order_acquire)) return (dm_net_mode_t)g_net_mode;
    pthread_once(&g_net_once, net_read_mode);
    return (dm_net_mode_t)g_net_mode;
}
int dm_net_enabled(void) { return dm_net_mode() != DM_NET_OFF; }

// Never call net_error while holding a host mutex: dm_sk_set_errno writes guest *__errno_location().
static int net_error(int e) { dm_sk_set_errno(e); return -1; }
static int net_errno(int e) {   // Darwin's errno as Horizon's (Linux's) number
    switch (e) {
        case 0: return 0;
        case EPERM: return 1; case ENOENT: return 2; case EINTR: return 4; case EIO: return 5;
        case ENXIO: return 6; case EBADF: return 9; case EAGAIN: return 11; case ENOMEM: return 12;
        case EACCES: return 13; case EFAULT: return 14; case EBUSY: return 16; case EEXIST: return 17;
        case ENODEV: return 19; case EINVAL: return 22; case ENFILE: return 23; case EMFILE: return 24;
        case EPIPE: return 32; case ENAMETOOLONG: return 36; case ENOSYS: return 38; case EOVERFLOW: return 75;
        case ENOTSOCK: return 88; case EDESTADDRREQ: return 89; case EMSGSIZE: return 90;
        case EPROTOTYPE: return 91; case ENOPROTOOPT: return 92; case EPROTONOSUPPORT: return 93;
        case ESOCKTNOSUPPORT: return 94; case EOPNOTSUPP: return 95; case EPFNOSUPPORT: return 96;
        case EAFNOSUPPORT: return 97; case EADDRINUSE: return 98; case EADDRNOTAVAIL: return 99;
        case ENETDOWN: return 100; case ENETUNREACH: return 101; case ENETRESET: return 102;
        case ECONNABORTED: return 103; case ECONNRESET: return 104; case ENOBUFS: return 105;
        case EISCONN: return 106; case ENOTCONN: return 107; case ESHUTDOWN: return 108;
        case ETIMEDOUT: return 110; case ECONNREFUSED: return 111; case EHOSTDOWN: return 112;
        case EHOSTUNREACH: return 113; case EALREADY: return 114; case EINPROGRESS: return 115;
        case ECANCELED: return 125; default: return 5;
    }
}
static int net_host_result(int result, int err) { return result < 0 ? net_error(net_errno(err)) : result; }
static uint64_t net_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (uint64_t)t.tv_sec * 1000 + (uint64_t)t.tv_nsec / 1000000; }

// Returns 0 on success or a Horizon errno without setting the caller's errno (used directly by dm_net_poll for POLLNVAL, where poll itself succeeds).
// Poll, Fcntl and the event descriptor's own waits take any descriptor (any=1); socket operations take only a socket and fail on an event descriptor with ENOTSOCK (88).
static int net_borrow_raw(int guest, net_ref *r, int any) {
    if (!dm_net_owns(guest)) return 9;
    int slot = guest - DM_NET_FD_BASE;
    dm_host_mutex_lock(&g_net_lock);
    if (!g_net[slot].used) { pthread_mutex_unlock(&g_net_lock); return 9; }
    if (!any && g_net[slot].type == NET_EVENT) { pthread_mutex_unlock(&g_net_lock); return 88; }
    net_slot s = g_net[slot];
    int fd = fcntl(s.native, F_DUPFD_CLOEXEC, 0), err = errno;
    pthread_mutex_unlock(&g_net_lock);
    if (fd < 0) { int e = net_errno(err); return e ? e : 5; }
    *r = (net_ref){.fd = fd, .slot = slot, .nonblock = s.nonblock, .type = s.type, .relay = s.relay,
        .generation = s.generation, .send_ms = s.send_ms, .recv_ms = s.recv_ms}; return 0;
}
static int net_borrow(int guest, net_ref *r) { int e = net_borrow_raw(guest, r, 0); return e ? net_error(e) : 0; }
static int net_borrow_any(int guest, net_ref *r) { int e = net_borrow_raw(guest, r, 1); return e ? net_error(e) : 0; }
// Hold g_net_lock only across non-blocking operations, never across readiness waits or net_error().
static net_slot *net_lock_slot(const net_ref *r) {
    dm_host_mutex_lock(&g_net_lock);
    net_slot *s = &g_net[r->slot];
    if (s->used && s->generation == r->generation) return s;
    pthread_mutex_unlock(&g_net_lock);
    net_error(9);
    return NULL;
}
static int net_live(const net_ref *r) {
    dm_host_mutex_lock(&g_net_lock);
    int live = g_net[r->slot].used && g_net[r->slot].generation == r->generation;
    pthread_mutex_unlock(&g_net_lock); return live;
}

// ---------- Relay transport (DM_NETWORK=relay): switch-lan-play wire protocol + pseudo-room ----------
// Wire: one UDP datagram to the relay server, byte0 type (0 keepalive, 1 IPv4 raw packet, 2 ping).
// The server broadcasts unknown destinations and caches srcIP->endpoint (~30s); there are no server rooms,
// so DM_ROOM hashes to 10.13.<hash>.0/24 and inbound sources outside that /24 are dropped here.
// Guest UDP sockets are virtual (RX queue below, socketpair wakeup in the slot's native/peer fds);
// LDN-port datagrams go to the handler hle_ldn.c registers. TCP stays loopback-native only.
struct relay_rx {
    relay_rx *next;
    uint32_t src_n;
    uint16_t src_port;   // host order
    size_t len;
    uint8_t data[];
};
static pthread_mutex_t g_relay_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_relay_sock = -1;   // supervisor/starter publish, guest+LDN threads read: atomic, and senders dup under g_relay_lock/g_lw_lock
static struct sockaddr_in g_relay_server;   // g_relay_lock only
static _Atomic uint32_t g_relay_vip_n, g_relay_bcast_n;   // network order; 0 until computed/joined
static uint64_t g_relay_last_try;   // g_relay_lock only
static int g_relay_starting;        // g_relay_lock only: a starter is resolving/connecting off-lock (or relay_restart reserved it for its starter)
static int g_relay_restarting;      // g_relay_lock only: relay_restart claimed the teardown; guest starts must not capture the old vip/socket meanwhile
static _Atomic int g_relay_thread_gen;   // bumped to retire threads from a failed/superseded relay start
static _Atomic uint32_t g_relay_seen[16];   // relay-mode vips heard from: unicast to an unseen vip would be broadcast by the server to the whole room
static _Atomic(dm_relay_ldn_fn) g_relay_ldn_handler;
static _Atomic int g_relay_drop_log;
static _Atomic int g_relay_collision_count;   // own-vip packets seen since the last (re)start: a vip collision in the room
static _Atomic int g_relay_rerolls;           // bounded vip re-rolls per process (a spoofer must not churn our identity)
static uint64_t g_relay_last_reroll;          // g_relay_lock only
static int g_relay_vip_epoch;                 // g_relay_lock only: folded into the vip seed on re-roll
static void relay_restart(int reroll_vip, int gen, int main_fd);   // plain-relay reconnect / vip re-roll, defined with relay_start_internal
enum { LW_MAX_PAYLOAD = 1472 };   // LANywhere DATA cap; the relay transport uses the same one-datagram cap
static int lw_send_data(uint32_t dst_n, uint16_t dst_port, uint16_t src_port, const void *buf, size_t len);   // LANywhere core below
static uint32_t relay_fnv(const char *s, uint32_t h) {
    for (; s && *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    return h;
}
static void relay_seen_add(uint32_t vip_n) {
    if (!vip_n) return;
    for (int i = 0; i < 16; i++) if (atomic_load_explicit(&g_relay_seen[i], memory_order_relaxed) == vip_n) return;
    for (int i = 0; i < 16; i++) {
        uint32_t empty = 0;
        if (atomic_compare_exchange_strong_explicit(&g_relay_seen[i], &empty, vip_n, memory_order_relaxed, memory_order_relaxed)) return;
    }
    atomic_store_explicit(&g_relay_seen[0], vip_n, memory_order_relaxed);   // full: evict one slot, a live peer re-registers on its next packet
}
static int relay_seen_has(uint32_t vip_n) {
    for (int i = 0; i < 16; i++) if (atomic_load_explicit(&g_relay_seen[i], memory_order_relaxed) == vip_n) return 1;
    return 0;
}
static void relay_compute_vip(void) {   // caller holds g_relay_lock
    if (g_relay_vip_n) return;
    const char *room = getenv("DM_ROOM");
    if (!room || !*room) room = "banana";
    uint32_t h = relay_fnv(room, 2166136261u);
    unsigned subnet = (unsigned)((h >> 16) ^ h) & 0xffu;
    struct timespec t; clock_gettime(CLOCK_REALTIME, &t);
    uint32_t seed = relay_fnv(getenv("DM_USER"), h ^ (uint32_t)getpid() * 2654435761u ^
                              (uint32_t)t.tv_sec * 40503u ^ (uint32_t)t.tv_nsec);
    seed ^= (uint32_t)g_relay_vip_epoch * 0x9e3779b9u;   // re-roll after a collision must not re-derive the same vip
    seed ^= seed >> 13; seed *= 0x5bd1e995u; seed ^= seed >> 15;
    unsigned host = 2u + seed % 253u;   // 2..254: never the /24 network (.0) or broadcast (.255) address
    atomic_store_explicit(&g_relay_bcast_n, htonl(0x0a0d0000u | subnet << 8 | 0xffu), memory_order_release);
    atomic_store_explicit(&g_relay_vip_n, htonl(0x0a0d0000u | subnet << 8 | host), memory_order_release);   // vip published last
}
static int lw_mode(void) { return g_net_mode == DM_NET_LANYWHERE; }   // no dm_net_mode(): supervisor/handler threads
uint32_t dm_relay_vip(void) {
    if (g_relay_vip_n) return g_relay_vip_n;
    if (!dm_net_relay_enabled()) return 0;
    if (lw_mode()) return 0;   // server-assigned in ROOM; 0 until joined (dm_relay_start waits briefly)
    pthread_mutex_lock(&g_relay_lock); relay_compute_vip(); pthread_mutex_unlock(&g_relay_lock);
    return g_relay_vip_n;
}
uint32_t dm_relay_mask(void) { return dm_relay_vip() ? htonl(lw_mode() ? 0xffff0000u : 0xffffff00u) : 0; }
uint32_t dm_relay_broadcast(void) { return dm_relay_vip() ? (uint32_t)g_relay_bcast_n : 0; }
// A unicast destination that is a real host address in the virtual subnet: not the network
// or broadcast address (LANywhere /16: only 10.13.0.0 and 10.13.255.255; relay /24: .0/.255).
static int relay_dst_host(uint32_t dst_n) {
    uint32_t vip = g_relay_vip_n;
    if (!vip || !dst_n) return 0;
    if (lw_mode()) return (ntohl(dst_n) & 0xffff0000u) == 0x0a0d0000u &&
        ntohl(dst_n) != 0x0a0d0000u && ntohl(dst_n) != 0x0a0dffffu;
    unsigned host = ntohl(dst_n) & 0xffu;
    return (dst_n & htonl(0xffffff00u)) == (vip & htonl(0xffffff00u)) && host && host != 0xffu;
}
void dm_relay_set_ldn_handler(dm_relay_ldn_fn fn) {
    atomic_store_explicit(&g_relay_ldn_handler, fn, memory_order_release);
}
static int relay_in_subnet(uint32_t addr_n) {
    if (lw_mode()) return (ntohl(addr_n) & 0xffff0000u) == 0x0a0d0000u;   // 10.13.0.0/16 room network
    uint32_t vip = g_relay_vip_n;
    return vip && (addr_n & htonl(0xffffff00u)) == (vip & htonl(0xffffff00u));
}
static uint16_t relay_checksum(const void *data, size_t len, uint32_t sum) {
    const uint8_t *p = data;
    while (len > 1) { sum += (uint32_t)p[0] << 8 | p[1]; p += 2; len -= 2; }
    if (len) sum += (uint32_t)p[0] << 8;
    while (sum >> 16) sum = (sum & 0xffffu) + (sum >> 16);
    return (uint16_t)~sum;
}
// Build [type=1][IPv4][UDP][payload] and send it to the relay. No dm_net_mode() call here:
// the LDN handler runs on the recv thread while startup may still hold the mode once.
static int relay_send_raw(int fd, uint32_t vip_n, uint32_t dst_n, uint16_t dst_port, uint16_t src_port,
                          const void *buf, size_t len) {
    if (fd < 0 || !vip_n) return -1;
    if (len > LW_MAX_PAYLOAD) return -2;   // one relay datagram: larger guest UDP gets EMSGSIZE, never silent fragmentation/loss
    size_t total = 1 + 20 + 8 + len;
    uint8_t pkt[1 + 20 + 8 + LW_MAX_PAYLOAD];
    memset(pkt, 0, 1 + 20 + 8);
    pkt[0] = 1;
    uint8_t *ip = pkt + 1, *udp = ip + 20;
    ip[0] = 0x45;   // IPv4, ihl 5
    uint16_t ip_len = htons((uint16_t)(20 + 8 + len));
    memcpy(ip + 2, &ip_len, 2);
    static _Atomic uint16_t ip_id;
    uint16_t id = htons(atomic_fetch_add(&ip_id, 1));
    memcpy(ip + 4, &id, 2);
    ip[8] = 64; ip[9] = 17;   // TTL, UDP
    memcpy(ip + 12, &vip_n, 4);
    memcpy(ip + 16, &dst_n, 4);
    uint16_t c = htons(relay_checksum(ip, 20, 0));
    memcpy(ip + 10, &c, 2);
    uint16_t sp = htons(src_port), dp = htons(dst_port), ul = htons((uint16_t)(8 + len));
    memcpy(udp, &sp, 2); memcpy(udp + 2, &dp, 2); memcpy(udp + 4, &ul, 2);
    if (len) memcpy(udp + 8, buf, len);
    uint32_t pseudo = 0;   // src, dst, zero+proto, UDP length (network-order words summed host-side)
    const uint8_t *a = ip + 12;
    for (int i = 0; i < 8; i += 2) pseudo += (uint32_t)a[i] << 8 | a[i + 1];
    pseudo += 17 + (uint32_t)(8 + len);
    uint16_t uc = relay_checksum(udp, 8 + len, pseudo);
    if (!uc) uc = 0xffff;
    uc = htons(uc); memcpy(udp + 6, &uc, 2);
    ssize_t sent = send(fd, pkt, total, MSG_DONTWAIT);
    return sent == (ssize_t)total ? 0 : -1;
}
int dm_relay_send_udp(uint32_t dst_n, uint16_t dst_port, uint16_t src_port, const void *buf, size_t len) {
    if (len > LW_MAX_PAYLOAD) return -2;
    if (g_net_mode == DM_NET_LANYWHERE) return lw_send_data(dst_n, dst_port, src_port, buf, len);
    int broadcast = dst_n == (uint32_t)g_relay_bcast_n || dst_n == INADDR_BROADCAST;
    // The relay server broadcasts unknown destinations to the whole room: a unicast to a
    // vip we have never heard from (or a network/broadcast address) must not leak that way.
    if (!broadcast && (!relay_dst_host(dst_n) || !relay_seen_has(dst_n))) return -1;
    pthread_mutex_lock(&g_relay_lock);
    int fd = g_relay_sock >= 0 ? dup(g_relay_sock) : -1;   // dup under the lock: a restart closing the old fd cannot reuse it under us
    pthread_mutex_unlock(&g_relay_lock);
    if (fd < 0) return -1;
    int rc = relay_send_raw(fd, g_relay_vip_n, dst_n, dst_port, src_port, buf, len);
    close(fd);
    return rc;
}
// Enqueue one inbound datagram to matching guest UDP slot(s). Broadcast dst: every match; unicast: first.
// Nodes are allocated and filled before g_net_lock is taken (a malloc under the socket-table
// lock stalls every guest socket call); only linking, and dup'ing wakeup fds, happens under it.
static int relay_guest_match(const net_slot *s, uint32_t src_n, uint32_t dst_n, uint16_t dst_port, uint16_t src_port) {
    if (!s->used || !s->relay || s->type != 2 || s->shutdown_rd || s->bound_port != dst_port) return 0;
    if (s->bound_addr && s->bound_addr != dst_n && s->bound_addr != (uint32_t)g_relay_vip_n &&
        (ntohl(s->bound_addr) >> 24) != 127) return 0;
    if (s->connection == NET_RELAY_PEER &&
        (s->conn_addr != src_n || s->conn_port != htons(src_port))) return 0;
    return 1;
}
static void relay_deliver_guest(uint32_t src_n, uint16_t src_port, uint32_t dst_n, uint16_t dst_port,
                                const uint8_t *buf, size_t len) {
    int broadcast = dst_n == (uint32_t)g_relay_bcast_n || dst_n == INADDR_BROADCAST;
    dm_host_mutex_lock(&g_net_lock);
    int want = 0;
    for (int i = 0; i < NET_SLOTS; i++)
        if (relay_guest_match(&g_net[i], src_n, dst_n, dst_port, src_port)) { want++; if (!broadcast) break; }
    pthread_mutex_unlock(&g_net_lock);
    if (!want) return;
    relay_rx **nodes = calloc((size_t)want, sizeof *nodes);
    if (!nodes) return;
    int made = 0;
    for (; made < want; made++) {
        nodes[made] = malloc(sizeof **nodes + len);
        if (!nodes[made]) break;
        nodes[made]->next = NULL; nodes[made]->src_n = src_n; nodes[made]->src_port = src_port; nodes[made]->len = len;
        if (len) memcpy(nodes[made]->data, buf, len);
    }
    relay_rx *trash[64]; int ntrash = 0;
    int used = 0;
    dm_host_mutex_lock(&g_net_lock);
    for (int i = 0; i < NET_SLOTS && used < made; i++) {
        net_slot *s = &g_net[i];
        if (!relay_guest_match(s, src_n, dst_n, dst_port, src_port)) continue;
        relay_rx *node = nodes[used++];
        if (s->rx_count >= 256 && s->rx_head) {   // drop oldest, freed after unlocking
            relay_rx *old = s->rx_head; s->rx_head = old->next; s->rx_count--;
            if (!s->rx_head) s->rx_tail = NULL;
            if (ntrash < 64) trash[ntrash++] = old; else free(old);
        }
        int was_empty = s->rx_count == 0;
        if (s->rx_tail) s->rx_tail->next = node; else s->rx_head = node;
        s->rx_tail = node; s->rx_count++;
        // Wakeup byte is sent under g_net_lock, atomically with the empty->non-empty
        // transition: byte present iff rx_count > 0. Sending after unlocking let a
        // receiver's drain eat a newer packet's byte (poll hangs with data queued)
        // or leave a stale byte behind (poll busy-loops on an empty queue). The peer
        // end is non-blocking and one byte per socket, so this never blocks; EAGAIN
        // would mean a byte is already queued, which is the readable state we want.
        // No wakeup cap: every matching slot (up to NET_SLOTS) is woken.
        if (was_empty && s->peer >= 0) (void)send(s->peer, "", 1, MSG_DONTWAIT);
        if (!broadcast) break;
    }
    pthread_mutex_unlock(&g_net_lock);
    for (int i = used; i < made; i++) free(nodes[i]);
    free(nodes);
    for (int i = 0; i < ntrash; i++) free(trash[i]);
}
static void relay_queue_clear_locked(net_slot *s) {   // g_net_lock held
    if (!s->relay) return;
    while (s->rx_head) { relay_rx *n = s->rx_head; s->rx_head = n->next; free(n); }
    s->rx_tail = NULL; s->rx_count = 0;
    if (s->native >= 0) { char b[64]; while (recv(s->native, b, sizeof b, MSG_DONTWAIT) > 0) {} }
}
static uint16_t relay_alloc_port_locked(void) {   // g_net_lock held; ephemeral, unused by relay slots
    static unsigned next = 49152;
    for (int tries = 0; tries < 16384; tries++) {
        uint16_t port = (uint16_t)(49152 + (next++ - 49152) % 16384);
        int used = 0;
        for (int i = 0; i < NET_SLOTS; i++)
            if (g_net[i].used && g_net[i].relay && g_net[i].bound_port == port) { used = 1; break; }
        if (!used) return port;
    }
    return 0;
}
static void relay_recv_packet(const uint8_t *pkt, size_t n, int gen, int main_fd) {
    if (n < 1 || pkt[0] != 1) return;   // keepalive/ping need no answer
    const uint8_t *ip = pkt + 1;
    size_t ip_avail = n - 1;
    if (ip_avail < 20 || (ip[0] >> 4) != 4) return;
    size_t ihl = (ip[0] & 0xfu) * 4;
    uint16_t total; memcpy(&total, ip + 2, 2); total = ntohs(total);
    uint16_t frag; memcpy(&frag, ip + 6, 2); frag = ntohs(frag);
    if (ihl < 20 || total < ihl + 8 || total > ip_avail || ip[9] != 17 || (frag & 0x3fffu)) return;
    if (relay_checksum(ip, ihl, 0)) return;
    uint32_t src_n, dst_n;
    memcpy(&src_n, ip + 12, 4); memcpy(&dst_n, ip + 16, 4);
    unsigned src_host = ntohl(src_n) & 0xffu;
    int own_vip = src_n == (uint32_t)g_relay_vip_n && g_relay_vip_n;
    if (!own_vip && (!relay_in_subnet(src_n) || !src_host || src_host == 0xffu)) {
        if (atomic_fetch_add(&g_relay_drop_log, 1) < 8) {
            char a[INET_ADDRSTRLEN]; struct in_addr ia = {.s_addr = src_n};
            fprintf(stderr, "relay: drop packet from outside room %s\n",
                    inet_ntop(AF_INET, &ia, a, sizeof a) ? a : "?");
        }
        return;
    }
    if (dst_n != (uint32_t)g_relay_vip_n && dst_n != (uint32_t)g_relay_bcast_n && dst_n != INADDR_BROADCAST) return;
    const uint8_t *udp = ip + ihl;
    uint16_t src_port, dst_port, ulen, ucheck;
    memcpy(&src_port, udp, 2); memcpy(&dst_port, udp + 2, 2);
    memcpy(&ulen, udp + 4, 2); memcpy(&ucheck, udp + 6, 2);
    src_port = ntohs(src_port); dst_port = ntohs(dst_port); ulen = ntohs(ulen);
    if (ulen < 8 || ihl + ulen > total) return;
    if (ucheck) {
        uint32_t pseudo = 0; const uint8_t *a = ip + 12;
        for (int i = 0; i < 8; i += 2) pseudo += (uint32_t)a[i] << 8 | a[i + 1];
        pseudo += 17 + ulen;
        if (relay_checksum(udp, ulen, pseudo)) return;
    }
    const uint8_t *payload = udp + 8;
    size_t plen = ulen - 8;
    if (plen > LW_MAX_PAYLOAD) return;   // same one-datagram cap as outbound (LDN frames are ~1.2 KB)
    if (own_vip) {
        // Server excludes the sender, so a packet from our own vip is another client
        // with our vip -- but only count it toward a re-roll once it is addressed to
        // us/broadcast (checked above) and carries a valid, present UDP checksum:
        // counting any own-vip packet before those checks let a room peer force an
        // identity teardown with 3 unchecked packets. A crafted valid packet is
        // still indistinguishable from a real collision on this unauthenticated
        // transport; relay_restart's re-roll cap/spacing bounds that churn.
        if (!ucheck) return;
        int collisions = atomic_fetch_add(&g_relay_collision_count, 1) + 1;
        if (collisions < 8)
            fprintf(stderr, "relay: packet from our own vip (address collision in room, %d seen)\n", collisions);
        // Bounded re-roll: 3 own-vip packets (a colliding peer's scan probes
        // alone reach that) retire this vip and rejoin with a fresh one.
        if (collisions == 3 || (collisions > 3 && collisions % 64 == 0)) relay_restart(1, gen, main_fd);   // spaced retries, no per-packet log spam
        return;
    }
    relay_seen_add(src_n);   // checksum-validated room peer: unicast back to it will not be server-broadcast
    if (dst_port == 11452 || dst_port == 11453 || dst_port == 11454 || src_port == 11452) {
        dm_relay_ldn_fn fn = atomic_load_explicit(&g_relay_ldn_handler, memory_order_acquire);
        if (fn) fn(src_n, src_port, dst_port, payload, plen);
        return;
    }
    relay_deliver_guest(src_n, src_port, dst_n, dst_port, payload, plen);
}
typedef struct { int fd; int gen; int main_fd; uint32_t vip_n, bcast_n; uint8_t *buf; } relay_thread_arg;
static void *relay_recv_thread(void *raw) {
    relay_thread_arg *arg = raw;
    int fd = arg->fd, gen = arg->gen, main_fd = arg->main_fd; uint8_t *buf = arg->buf; free(arg);
    int poll_errors = 0;
    while (gen == atomic_load_explicit(&g_relay_thread_gen, memory_order_acquire)) {
        struct pollfd p = {.fd = fd, .events = POLLIN};
        int r = poll(&p, 1, 1000);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) {
            // A persistent poll error used to spin this thread at 100% CPU.
            // Back off, then retire the socket and reconnect (bounded by
            // relay_restart's generation/fd guard).
            if (++poll_errors >= 5) { relay_restart(0, gen, main_fd); break; }
            poll(NULL, 0, 100);
            continue;
        }
        poll_errors = 0;
        if (r <= 0) continue;
        for (int k = 0; k < 64; k++) {
            if (gen != atomic_load_explicit(&g_relay_thread_gen, memory_order_acquire)) break;   // retired mid-batch (collision re-roll)
            ssize_t got = recv(fd, buf, 65536, MSG_DONTWAIT);
            if (got < 0) break;   // includes ICMP-refused on a connected UDP socket; keepalive re-registers
            relay_recv_packet(buf, (size_t)got, gen, main_fd);
        }
    }
    close(fd); free(buf);
    return NULL;
}
static void *relay_keepalive_thread(void *raw) {
    relay_thread_arg *arg = raw;
    int fd = arg->fd, gen = arg->gen, main_fd = arg->main_fd;
    uint32_t vip_n = arg->vip_n, bcast_n = arg->bcast_n; free(arg);
    int send_failures = 0;
    while (gen == atomic_load_explicit(&g_relay_thread_gen, memory_order_acquire)) {
        uint8_t keepalive = 0;
        ssize_t ka = send(fd, &keepalive, 1, MSG_DONTWAIT);
        // A type-1 broadcast also registers vip->endpoint in the server cache, so unicast replies route back.
        // Port 9 (discard): peers' guest demux drops it (no socket bound there in practice).
        int reg = relay_send_raw(fd, vip_n, bcast_n, 9, 9, "dm-relay", 8);
        // Plain relay had no reconnect: a dead route/server left this socket
        // published forever and every later dm_relay_start() reported success.
        // Three straight iterations with a failed send (~30 s) retire it and
        // reconnect on a fresh socket (same vip; only a collision re-rolls).
        // Either send counts: on a connected UDP socket an ICMP refusal
        // fails exactly one send, so requiring both would never trigger.
        if (ka < 0 || reg < 0) {
            if (++send_failures >= 3) { relay_restart(0, gen, main_fd); break; }
        } else send_failures = 0;
        sleep(10);
    }
    close(fd);
    return NULL;
}
// ---------- LANywhere transport (DM_NETWORK=lanywhere): augustocco/lanywhere room protocol ----------
// Source of truth: github.com/augustocco/lanywhere docs/PROTOCOL.md + server/relay/server.js (read 2026-12-23).
// TCP 11460 control: frame = u16le len(rest) | u8 type | body. CREATE 0x01 {u64le game, nick[32], u8 feat=1},
// JOIN 0x02 {code[6], nick[32], u64le game, u8 feat=1}, LEAVE 0x03, RELAY 0x04 {u8 dest|0xFF, payload},
// PING 0x05 (5s; server drops after 20s idle), RESUME 0x06 {u32le token, code[6]}, PUBLISH 0x07, FIND 0x08.
// Server: ROOM 0x81 {code[6], u8 index, u32le ip, u32le token, u64le game, u8 n, n*{u8,u32le ip,nick[32]}},
// MEMBER_JOINED 0x82, MEMBER_LEFT 0x83 {u8}, RELAY 0x84 {u8 src, payload}, ERROR 0x85 {u8 code, text},
// PONG 0x86, GROUPS 0x87. IPs are host-order numerics written little-endian (10.13.x.x, /16, bcast .255.255).
// UDP 11460 data: u32le magic 0x594E414C ("LANY") | u8 type | body. REGISTER 0x01/KEEPALIVE 0x03 {u32le token},
// DATA 0x02 {u32le token, u32le dst_ip, u16le src_port, u16le dst_port, payload<=1472};
// REGISTERED 0x81, DATA 0x82 {u32le src_ip, u16le src_port, u16le dst_port, payload}.
// LDN control rides TCP RELAY as u8 LdnMsg (1 SCAN, 2 SCAN_RESP NetworkInfo 0x480, 3 CONNECT NodeInfo 0x40,
// 4 SYNC NetworkInfo, 5 DISCONNECT) -- exactly hle_ldn.c's payloads, type+1 vs ldn_mitm LAN framing.
// Seat grace: TCP drop without LEAVE keeps index/ip/token 60s; RESUME reclaims the same seat, so the LDN
// node identity (vip, and the MAC derived from it in hle_ldn.c) survives reconnects. Open groups
// (PUBLISH/FIND) are NOT implemented: private-room SCAN over RELAY is the discovery path here.
enum { LW_MAX_MEMBERS = 8, LW_TCP_MAX_FRAME = 4096 };
static pthread_mutex_t g_lw_lock = PTHREAD_MUTEX_INITIALIZER;        // state below
static pthread_mutex_t g_lw_tcp_send_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_lw_tcp = -1;                                            // control socket, -1 when down
static int g_lw_started;
static uint32_t g_lw_token;
static char g_lw_code[7];                                            // room code once known ("" = create)
static int g_lw_index = -1;
static uint32_t g_lw_member_vip[LW_MAX_MEMBERS];                     // network order, 0 = empty seat
static int g_lw_was_host;                                            // seat 0 (or the launcher's pre-created host seat)
static int g_lw_force_create;                                        // next hello CREATEs a fresh room (host's room/seat is gone)
static _Atomic int g_lw_registered;
static _Atomic uint32_t g_lw_register_pending;   // token of the latest REGISTER sent since the gate last closed; REGISTERED carries no token, so it may only answer that REGISTER
static _Atomic int g_lw_seat_confirmed;   // a ROOM frame for the current connection confirmed our seat; REGISTERED alone never opens the gate
static int g_lw_hello_resume;             // g_lw_lock only: the hello on this connection was RESUME (an ERROR reply then means the seat/token is bad)
static _Atomic int g_lw_room_dead;   // ERROR ended this session: supervisor breaks and reconnects; the hello choice is in the state above
static _Atomic int g_lw_retry_wait_ms;   // extra reconnect delay after a rate/cap ERROR, consumed by the supervisor
static int lw_ready(void) {
    return atomic_load_explicit(&g_lw_seat_confirmed, memory_order_acquire) &&
           atomic_load_explicit(&g_lw_registered, memory_order_acquire) && g_relay_vip_n;
}
// Close the ready gate. Callers that also change token/code/members/vip do so under
// g_lw_lock with this inside the same critical section, so no sender can observe a
// new token paired with the old vip (or the reverse) through lw_ready().
static void lw_gate_close(void) {
    atomic_store_explicit(&g_lw_register_pending, 0, memory_order_release);
    atomic_store_explicit(&g_lw_registered, 0, memory_order_release);
    atomic_store_explicit(&g_lw_seat_confirmed, 0, memory_order_release);
}
static void lw_deliver_ldn(uint32_t src_n, uint8_t ldn_msg, const uint8_t *data, size_t len);
static int lw_join_code(char out[7]);
// Tell LDN every captured peer left, then (when our own identity ends) that our old vip left
// too, so a stale AP/station built on it is torn down instead of advertising a dead address.
static void lw_notify_departure(const uint32_t peers[LW_MAX_MEMBERS], uint32_t old_vip_n, int notify_self) {
    for (int i = 0; i < LW_MAX_MEMBERS; i++)
        if (peers[i] && peers[i] != old_vip_n) lw_deliver_ldn(peers[i], 5, NULL, 0);
    if (notify_self && old_vip_n) lw_deliver_ldn(old_vip_n, 5, NULL, 0);
}
static uint64_t g_lw_last_wait;
static void lw_put16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static void lw_put32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i)); }
static void lw_put64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i)); }
static uint16_t lw_get16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t lw_get32(const uint8_t *p) { uint32_t v = 0; for (int i = 3; i >= 0; i--) v = v << 8 | p[i]; return v; }
static int lw_tcp_send_frame(uint8_t type, const void *body, size_t len) {
    if (len + 1 > LW_TCP_MAX_FRAME) return -1;
    uint8_t frame[3 + LW_TCP_MAX_FRAME];
    lw_put16(frame, (uint16_t)(len + 1)); frame[2] = type;
    if (len) memcpy(frame + 3, body, len);
    size_t total = 3 + len, sent = 0;
    pthread_mutex_lock(&g_lw_tcp_send_lock);
    pthread_mutex_lock(&g_lw_lock); int fd = g_lw_tcp >= 0 ? dup(g_lw_tcp) : -1; pthread_mutex_unlock(&g_lw_lock);
    int rc = -1;
    uint64_t deadline = net_ms() + 2000;
    while (fd >= 0 && sent < total) {
        ssize_t w = send(fd, frame + sent, total - sent, MSG_DONTWAIT);
        if (w > 0) { sent += (size_t)w; continue; }
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && net_ms() < deadline) {
            struct pollfd p = {.fd = fd, .events = POLLOUT};
            if (poll(&p, 1, 100) < 0 && errno != EINTR) break;
            continue;
        }
        break;
    }
    if (sent == total) rc = 0;
    else if (sent > 0 && fd >= 0) shutdown(fd, SHUT_RDWR);   // partial frame: stream desynced, force reconnect
    if (fd >= 0) close(fd);
    pthread_mutex_unlock(&g_lw_tcp_send_lock);
    return rc;
}
int dm_lanywhere_send_ldn(uint8_t ldn_msg, const void *data, size_t len, uint32_t dst_n) {
    if (!lw_mode() || !lw_ready() || len + 2 > LW_TCP_MAX_FRAME) return -1;   // gate LDN on ROOM+UDP REGISTERED
    uint8_t dest = 0xff;   // broadcast: all other members (server drops non-hosts' SYNC etc. in hle_ldn)
    if (dst_n && dst_n != INADDR_BROADCAST && dst_n != (uint32_t)g_relay_bcast_n) {
        dest = 0xfe;   // unicast to a vip with no seat must fail, never fall back to broadcast
        pthread_mutex_lock(&g_lw_lock);
        for (int i = 0; i < LW_MAX_MEMBERS; i++)
            if (g_lw_member_vip[i] == dst_n) { dest = (uint8_t)i; break; }
        pthread_mutex_unlock(&g_lw_lock);
        if (dest == 0xfe) return -1;
    }
    uint8_t body[2 + 0x480];
    if (len > 0x480) return -1;
    body[0] = dest; body[1] = ldn_msg;
    if (len) memcpy(body + 2, data, len);
    return lw_tcp_send_frame(0x04, body, len + 2);
}
static int lw_send_data(uint32_t dst_n, uint16_t dst_port, uint16_t src_port, const void *buf, size_t len) {
    if (len > LW_MAX_PAYLOAD) {
        static _Atomic int logn;
        if (atomic_fetch_add(&logn, 1) < 8)
            fprintf(stderr, "lanywhere: guest UDP %zu bytes exceeds protocol max %d, EMSGSIZE\n", len, LW_MAX_PAYLOAD);
        return -2;
    }
    int broadcast = dst_n == INADDR_BROADCAST || dst_n == (uint32_t)g_relay_bcast_n;
    pthread_mutex_lock(&g_lw_lock);
    uint32_t token = g_lw_token; int sock = g_relay_sock; int udp = sock >= 0 ? dup(sock) : -1;
    int member = broadcast;
    for (int i = 0; i < LW_MAX_MEMBERS; i++) if (g_lw_member_vip[i] == dst_n) member = 1;
    int ready = lw_ready();   // read with the token/members: gate changes take this lock too
    pthread_mutex_unlock(&g_lw_lock);
    if (udp < 0 || !token || !ready || !member) { if (udp >= 0) close(udp); return -1; }   // unknown unicast vip: drop here, not broadcast by the server
    uint8_t pkt[17 + LW_MAX_PAYLOAD];
    lw_put32(pkt, 0x594e414cu); pkt[4] = 0x02;
    lw_put32(pkt + 5, token); lw_put32(pkt + 9, ntohl(dst_n));
    lw_put16(pkt + 13, src_port); lw_put16(pkt + 15, dst_port);
    if (len) memcpy(pkt + 17, buf, len);
    ssize_t sent = send(udp, pkt, 17 + len, MSG_DONTWAIT);
    close(udp);
    return sent == (ssize_t)(17 + len) ? 0 : -1;
}
static void lw_udp_send_simple(uint8_t type) {   // REGISTER / KEEPALIVE
    pthread_mutex_lock(&g_lw_lock);
    uint32_t token = g_lw_token; int sock = g_relay_sock; int udp = sock >= 0 ? dup(sock) : -1;
    // Record the REGISTER's token before sending, under the same lock token changes
    // take: a REGISTERED may then only open the gate for a REGISTER actually sent
    // for the current token since the gate last closed (lw_on_room clears it via
    // lw_gate_close before its REGISTER), never for a retained/pre-ROOM token.
    if (type == 0x01 && udp >= 0 && token)
        atomic_store_explicit(&g_lw_register_pending, token, memory_order_release);
    pthread_mutex_unlock(&g_lw_lock);
    if (udp < 0 || !token) { if (udp >= 0) close(udp); return; }
    uint8_t pkt[9]; lw_put32(pkt, 0x594e414cu); pkt[4] = type; lw_put32(pkt + 5, token);
    ssize_t sent = send(udp, pkt, sizeof pkt, MSG_DONTWAIT); close(udp);
    if (type == 0x01 && sent != (ssize_t)sizeof pkt) {
        // The REGISTER never left: pending must not let a stale REGISTERED (for an
        // earlier REGISTER/token) open the gate as if this one had been acked.
        // CAS so a newer REGISTER's pending record is never cleared by this failure.
        uint32_t expected = token;
        atomic_compare_exchange_strong_explicit(&g_lw_register_pending, &expected, 0,
                                                memory_order_release, memory_order_relaxed);
    }
}
// Deliver an inbound LDN control message to hle_ldn.c by re-encoding it as an ldn_mitm LAN frame
// (12-byte header: u32 magic, u8 type, u8 comp=0, u16 len, u16 dlen=0, u16 0; host/LE fields as ldn_encode).
static void lw_deliver_ldn(uint32_t src_n, uint8_t ldn_msg, const uint8_t *data, size_t len) {
    if (ldn_msg < 1 || ldn_msg > 5 || len > 1536) return;
    if (ldn_msg != 5 && !lw_ready()) return;   // DISCONNECT always passes so stale peers clear
    uint16_t dst_port = ldn_msg == 2 ? 11453 : ldn_msg == 4 ? 11454 : 11452;
    uint8_t frame[12 + 1536];
    uint32_t magic = 0x11451400u; uint16_t blen = (uint16_t)len;
    memcpy(frame, &magic, 4); frame[4] = (uint8_t)(ldn_msg - 1); frame[5] = 0;
    memcpy(frame + 6, &blen, 2); memset(frame + 8, 0, 4);
    if (len) memcpy(frame + 12, data, len);
    dm_relay_ldn_fn fn = atomic_load_explicit(&g_relay_ldn_handler, memory_order_acquire);
    if (fn) fn(src_n, 11452, dst_port, frame, 12 + len);
}
// Returns 1 only when the ROOM frame was accepted and the seat published. The
// supervisor must not treat a rejected ROOM as joined (it cleared its hello/resume
// deadlines and then pinged forever, seatless).
static int lw_on_room(const uint8_t *b, size_t n) {
    if (n < 24) return 0;
    if (b[6] >= LW_MAX_MEMBERS || !lw_get32(b + 11)) return 0;
    for (int i = 0; i < 6; i++) if (!((b[i] >= 'A' && b[i] <= 'Z') || (b[i] >= '2' && b[i] <= '9'))) return 0;
    uint32_t vip_h = lw_get32(b + 7);
    if ((vip_h >> 16) != 0x0a0d || vip_h == 0x0a0d0000u || vip_h == 0x0a0dffffu) return 0;   // vip must be a 10.13.x.x host, not network/broadcast
    char code[7]; memcpy(code, b, 6); code[6] = 0;
    int index = b[6];
    uint32_t vip_n = htonl(vip_h), token = lw_get32(b + 11);
    unsigned count = b[23];
    // Member list must be exactly the frame's tail: 1..8 entries of 37 bytes, unique
    // seats and vips, and our own seat (when listed) naming our vip. A count past the
    // table or past the frame was previously trusted and silently truncated.
    if (count < 1 || count > LW_MAX_MEMBERS || n != 24 + (size_t)count * 37) return 0;
    {
        uint32_t seen_vip[LW_MAX_MEMBERS]; int seen_seat[LW_MAX_MEMBERS] = {0};
        for (unsigned i = 0; i < count; i++) {
            const uint8_t *m = b + 24 + (size_t)i * 37;
            int mi = m[0]; uint32_t mh = lw_get32(m + 1);
            if (mi >= LW_MAX_MEMBERS || seen_seat[mi]) return 0;
            if ((mh >> 16) != 0x0a0d || mh == 0x0a0d0000u || mh == 0x0a0dffffu) return 0;
            if (mi == index && mh != vip_h) return 0;
            for (unsigned j = 0; j < i; j++) if (seen_vip[j] == mh) return 0;
            seen_seat[mi] = 1; seen_vip[i] = mh;
        }
    }
    uint32_t old_peers[LW_MAX_MEMBERS], old_vip_n = g_relay_vip_n;
    pthread_mutex_lock(&g_lw_lock);
    int resumed = g_lw_token == token && old_vip_n == vip_n && g_lw_index == index;
    memcpy(old_peers, g_lw_member_vip, sizeof old_peers);
    g_lw_hello_resume = 0;   // hello answered: a later ERROR is not a RESUME refusal and must not destroy the seat as code 5
    memcpy(g_lw_code, code, 7); g_lw_index = index; g_lw_token = token;
    g_lw_was_host = index == 0;
    g_lw_force_create = 0;
    memset(g_lw_member_vip, 0, sizeof g_lw_member_vip);
    size_t off = 24;
    for (unsigned i = 0; i < count && off + 37 <= n; i++, off += 37) {
        int mi = b[off];
        uint32_t mh = lw_get32(b + off + 1);
        if (mi >= LW_MAX_MEMBERS || (mh >> 16) != 0x0a0d || mh == 0x0a0d0000u || mh == 0x0a0dffffu) continue;
        uint32_t mvip = htonl(mh);
        int dup = 0;
        for (int j = 0; j < LW_MAX_MEMBERS; j++) if (g_lw_member_vip[j] == mvip) dup = 1;
        if (!dup) g_lw_member_vip[mi] = mvip;
    }
    g_lw_member_vip[index] = vip_n;
    uint32_t new_peers[LW_MAX_MEMBERS];
    memcpy(new_peers, g_lw_member_vip, sizeof new_peers);
    lw_gate_close();   // inside the lock, with the new token: no new-token/old-vip window
    pthread_mutex_unlock(&g_lw_lock);
    // Peers that vanished while we were away (or every peer, if our identity changed under
    // a live LDN session) must leave the LDN group, not linger as ghosts. Notify before
    // publishing the new vip so LDN can tell our old identity from a peer's node.
    if (old_vip_n && old_vip_n != vip_n) lw_notify_departure(old_peers, old_vip_n, 1);
    else for (int i = 0; i < LW_MAX_MEMBERS; i++) {
        uint32_t was = old_peers[i];
        if (!was || was == vip_n) continue;
        int still = 0;
        for (int j = 0; j < LW_MAX_MEMBERS; j++) if (new_peers[j] == was) still = 1;
        if (!still) lw_deliver_ldn(was, 5, NULL, 0);
    }
    atomic_store_explicit(&g_relay_bcast_n, htonl(0x0a0dffffu), memory_order_release);
    atomic_store_explicit(&g_relay_vip_n, vip_n, memory_order_release);
    atomic_store_explicit(&g_lw_seat_confirmed, 1, memory_order_release);   // seat confirmed before REGISTER, so its REGISTERED may open the gate
    lw_udp_send_simple(0x01);   // REGISTER now; supervisor repeats until REGISTERED
    char vip[INET_ADDRSTRLEN]; struct in_addr a = {.s_addr = vip_n};
    atomic_store_explicit(&g_lw_room_dead, 0, memory_order_release);
    fprintf(stderr, "lanywhere: state=%s room=%s seat=%d members=%u (waiting for UDP REGISTERED)\n",
            index == 0 ? "hosting" : "joined", code, index, count);
    fprintf(stderr, "lanywhere: %s room %s seat %d vip %s/16 members %u\n",
            resumed ? "resumed" : "joined", code, index,
            inet_ntop(AF_INET, &a, vip, sizeof vip) ? vip : "?", count);
    return 1;
}
// Returns 1 when a ROOM frame was accepted (the supervisor's joined signal), else 0.
static int lw_on_tcp_frame(uint8_t type, const uint8_t *b, size_t n) {
    switch (type) {
    case 0x81: return lw_on_room(b, n);
    case 0x82: {   // MEMBER_JOINED {u8 index, u32le ip, nick[32]}
        if (n >= 37 && b[0] < LW_MAX_MEMBERS &&
            (lw_get32(b + 1) >> 16) == 0x0a0d && lw_get32(b + 1) != 0x0a0d0000u && lw_get32(b + 1) != 0x0a0dffffu) {
            uint32_t vip_n = htonl(lw_get32(b + 1)), replaced_n = 0;
            int accept = 0;
            pthread_mutex_lock(&g_lw_lock);
            // Never our own seat, never our own vip at another seat, and never a vip
            // already seated elsewhere: each would corrupt the roster senders and the
            // LDN identity checks rely on.
            if (b[0] != g_lw_index && vip_n != (uint32_t)g_relay_vip_n) {
                accept = 1;
                for (int i = 0; i < LW_MAX_MEMBERS; i++)
                    if (i != b[0] && g_lw_member_vip[i] == vip_n) accept = 0;
            }
            if (accept) {
                replaced_n = g_lw_member_vip[b[0]];
                g_lw_member_vip[b[0]] = vip_n;
            }
            pthread_mutex_unlock(&g_lw_lock);
            if (accept) {
                fprintf(stderr, "lanywhere: member joined seat %u nick %.32s\n", b[0], b + 5);
                if (replaced_n && replaced_n != vip_n) lw_deliver_ldn(replaced_n, 5, NULL, 0);   // seat changed hands without a LEFT: old node is a ghost
            }
        }
        break;
    }
    case 0x83: {   // MEMBER_LEFT {u8 index}: also drop its LDN node on the AP side
        if (n >= 1 && b[0] < LW_MAX_MEMBERS) {
            uint32_t vip_n = 0;
            pthread_mutex_lock(&g_lw_lock);
            if (b[0] != g_lw_index) {   // LEFT for our own seat is not ours to act on: clearing it breaks the roster while we still hold the seat
                vip_n = g_lw_member_vip[b[0]]; g_lw_member_vip[b[0]] = 0;
            }
            pthread_mutex_unlock(&g_lw_lock);
            if (vip_n) {
                fprintf(stderr, "lanywhere: member left seat %u\n", b[0]);
                if (vip_n != (uint32_t)g_relay_vip_n) lw_deliver_ldn(vip_n, 5, NULL, 0);
            }
        }
        break;
    }
    case 0x84: {   // RELAY {u8 src index, u8 LdnMsg, payload}
        if (n < 2 || b[0] >= LW_MAX_MEMBERS) break;
        pthread_mutex_lock(&g_lw_lock);
        uint32_t src_n = g_lw_member_vip[b[0]];
        pthread_mutex_unlock(&g_lw_lock);
        if (src_n && src_n != (uint32_t)g_relay_vip_n) lw_deliver_ldn(src_n, b[1], b + 2, n - 2);
        break;
    }
    case 0x85: {   // ERROR {u8 code, text}: 1 no room, 2 full, 3 other game, 5 resume seat gone, 6 cap, 7 rate, 8 update
        int code = n ? b[0] : 0;
        fprintf(stderr, "lanywhere: server error %d %.*s\n", code, (int)(n > 1 ? n - 1 : 0), b + 1);
        char join[7];
        int join_rc = lw_join_code(join);
        int join_intent = join_rc == 1;
        int room_invalid = join_rc < 0;   // invalid DM_ROOM: never fall back to CREATE (lw_send_hello errors)
        uint32_t peers[LW_MAX_MEMBERS], old_vip_n = g_relay_vip_n;
        int notify = 0;
        pthread_mutex_lock(&g_lw_lock);
        memcpy(peers, g_lw_member_vip, sizeof peers);
        int had_seat = g_lw_token != 0;
        // A RESUME refused for anything but cap/rate/update (6/7/8) means the token/seat
        // is not accepted: keeping it would RESUME-loop forever. Treat it as seat-gone.
        if (g_lw_hello_resume && code != 6 && code != 7 && code != 8) code = 5;
        g_lw_hello_resume = 0;   // consumed by this ERROR; the next hello re-arms it only if it is a RESUME
        lw_gate_close();   // every ERROR ends this session's gate, even when the seat is retained for RESUME
        if (code == 1 || code == 5) {
            // The room (1) or our seat in it (5) is gone. A host CREATEs a fresh room; a
            // joiner re-JOINs the same code (the host may still be there after a seat loss,
            // or may recreate). Creating a fresh room as a joiner strands it alone and, with
            // DM_ROOM still set, loops JOIN-dead -> CREATE -> JOIN-dead forever.
            notify = had_seat || old_vip_n;
            g_lw_token = 0; g_lw_index = -1;
            memset(g_lw_member_vip, 0, sizeof g_lw_member_vip);
            if ((g_lw_was_host || !join_intent) && !room_invalid) { g_lw_force_create = 1; g_lw_code[0] = 0; }
            else if (room_invalid) { g_lw_force_create = 0; g_lw_code[0] = 0; }
            else { g_lw_force_create = 0; memcpy(g_lw_code, join, 7); }
        } else if (had_seat) {
            // Full/game/cap/rate/update with a live seat: keep token/code/members/vip and
            // RESUME after a pause; clearing identity here turned a transient refusal into
            // a new room and a dead LDN session.
            if (code == 6 || code == 7 || code == 8)
                atomic_store_explicit(&g_lw_retry_wait_ms, 10000, memory_order_release);
        } else {
            // JOIN/CREATE refused before any seat: retry the same intent with backoff.
            notify = old_vip_n != 0;
            g_lw_index = -1;
            memset(g_lw_member_vip, 0, sizeof g_lw_member_vip);
            if (join_intent && !g_lw_was_host) { g_lw_force_create = 0; memcpy(g_lw_code, join, 7); }
            else if (!join_intent && !room_invalid) g_lw_force_create = 1;
            if (code == 6 || code == 7 || code == 8)
                atomic_store_explicit(&g_lw_retry_wait_ms, 10000, memory_order_release);
        }
        int identity_ends = code == 1 || code == 5 || !had_seat;
        pthread_mutex_unlock(&g_lw_lock);
        if (identity_ends) {
            if (notify) lw_notify_departure(peers, old_vip_n, 1);   // before vip clears: LDN tells self from a peer node by it
            atomic_store_explicit(&g_relay_vip_n, 0, memory_order_release);
        }
        atomic_store_explicit(&g_lw_room_dead, 1, memory_order_release);   // supervisor reconnects; hello follows the state above
        break;
    }
    case 0x86: break;   // PONG
    case 0x87: fprintf(stderr, "lanywhere: GROUPS reply (%u open groups) ignored, private-room mode\n", n ? b[0] : 0); break;
    default: fprintf(stderr, "lanywhere: unknown TCP frame 0x%02x len %zu\n", type, n); break;
    }
    return 0;
}
static void lw_on_udp(const uint8_t *pkt, size_t n) {
    if (n < 5 || lw_get32(pkt) != 0x594e414cu) return;
    if (pkt[4] == 0x81) {   // REGISTERED: only for a seat a ROOM frame confirmed on this
        // connection, and only answering a REGISTER sent for the current token since
        // the gate last closed. REGISTERED carries no token, so a delayed one for an
        // old token can still land after the new REGISTER and open the gate early;
        // that is healed, not trusted forever, because the supervisor keeps
        // re-REGISTERing periodically (below) instead of switching to KEEPALIVE, so
        // a lost new REGISTER is retried until the server really has this endpoint.
        pthread_mutex_lock(&g_lw_lock);   // against token/gate changes, which take this lock
        int accept = atomic_load_explicit(&g_lw_seat_confirmed, memory_order_acquire) &&
                     g_lw_token &&
                     atomic_load_explicit(&g_lw_register_pending, memory_order_acquire) == g_lw_token;
        int was = accept ? atomic_exchange_explicit(&g_lw_registered, 1, memory_order_acq_rel) : 1;
        pthread_mutex_unlock(&g_lw_lock);
        if (accept && !was)
            fprintf(stderr, "lanywhere: UDP registered, state=ready (LDN gate open)\n");
        return;
    }
    if (pkt[4] != 0x82 || n < 13) return;   // DATA {u32le src_ip, u16le src_port, u16le dst_port, payload}
    uint32_t src_n = htonl(lw_get32(pkt + 5));
    uint16_t src_port = lw_get16(pkt + 9), dst_port = lw_get16(pkt + 11);
    if (!relay_dst_host(src_n) || src_n == (uint32_t)g_relay_vip_n || !g_relay_vip_n) return;
    { int member = 0; pthread_mutex_lock(&g_lw_lock);
      for (int i = 0; i < LW_MAX_MEMBERS; i++) if (g_lw_member_vip[i] == src_n) member = 1;
      pthread_mutex_unlock(&g_lw_lock); if (!member) return; }
    const uint8_t *payload = pkt + 13; size_t plen = n - 13;
    if (plen > LW_MAX_PAYLOAD) return;   // protocol DATA cap, inbound too
    if (dst_port == 11452 || dst_port == 11453 || dst_port == 11454 || src_port == 11452) {
        dm_relay_ldn_fn fn = atomic_load_explicit(&g_relay_ldn_handler, memory_order_acquire);
        if (fn) fn(src_n, src_port, dst_port, payload, plen);
        return;
    }
    // Server does not carry the original dst: unicast and broadcast both arrive addressed to us.
    relay_deliver_guest(src_n, src_port, g_relay_vip_n, dst_port, payload, plen);   // atomic load converts
}
static void lw_nick(char out[32]) {
    const char *nick = getenv("DM_LANYWHERE_NICK");
    if (!nick || !*nick) nick = getenv("DM_USER");
    if (!nick || !*nick || (nick[0] >= '0' && nick[0] <= '9' && !nick[1])) nick = "Banana";
    memset(out, 0, 32); snprintf(out, 32, "%s", nick);
}
// 1 = DM_ROOM is a valid 6-char code to JOIN, 0 = CREATE (unset/"create"),
// -1 = DM_ROOM is set but invalid. Invalid is an error, never a silent
// CREATE: a mistyped code used to strand the joiner alone in a fresh room
// while the host waited in the real one.
static int lw_join_code(char out[7]) {
    const char *room = getenv("DM_ROOM");
    if (!room || !*room || !strcmp(room, "create") || !strcmp(room, "CREATE")) return 0;
    if (strlen(room) != 6) return -1;
    for (int i = 0; i < 6; i++) {
        char c = room[i];
        if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
        if (!((c >= 'A' && c <= 'Z') || (c >= '2' && c <= '9'))) return -1;
        out[i] = c;
    }
    out[6] = 0;
    return 1;
}
// Seed the launcher's pre-created host seat exactly once. Called from
// lw_start_internal before the supervisor spawns, not only from the first
// hello: until seeded, lw_has_seat() was false, so resolve/connect failures
// before the first hello backed off exponentially (to 30 s) and burned the
// server's 60 s seat grace before the first RESUME was ever sent.
static void lw_seed_launcher_seat(void) {
    pthread_mutex_lock(&g_lw_lock);
    static int seeded;
    if (!seeded) {   // launcher pre-created room: seed exactly once, valid or not
        seeded = 1;
        const char *tok = getenv("DM_LANYWHERE_TOKEN"); char join[7];
        if (tok && *tok && !g_lw_force_create && !g_lw_token && !g_lw_code[0] && lw_join_code(join) == 1) {
            char *end = NULL; unsigned long v = strtoul(tok, &end, 10);
            if (end && !*end && v >= 1 && v <= 0xfffffffful) {
                g_lw_token = (uint32_t)v;
                memcpy(g_lw_code, join, 7);
                g_lw_index = 0;
                g_lw_was_host = 1;   // the launcher created this room: if the seat is gone, CREATE fresh instead of re-JOINing a dead code forever
                fprintf(stderr, "lanywhere: launcher room %s, resuming host seat\n", join);
            } else {
                // An invalid token must not seed a RESUME/JOIN retry loop or a false
                // "resuming" log; fall through to the ordinary JOIN/CREATE choice once.
                fprintf(stderr, "lanywhere: launcher token invalid, ignoring it\n");
            }
        }
        if (tok && *tok) unsetenv("DM_LANYWHERE_TOKEN");   // consumed either way, never re-read
    }
    pthread_mutex_unlock(&g_lw_lock);
}
static int lw_send_hello(void) {   // RESUME if we hold a seat, else CREATE if forced/host, else JOIN the retained/DM_ROOM code, else CREATE
    char nick[32]; lw_nick(nick);
    const char *gid = getenv("DM_LANYWHERE_GAME_ID");
    uint64_t game = gid ? strtoull(gid, NULL, 0) : 0;
    lw_seed_launcher_seat();
    pthread_mutex_lock(&g_lw_lock);
    uint32_t token = g_lw_token; char code[7]; memcpy(code, g_lw_code, 7);
    int force_create = g_lw_force_create;
    g_lw_hello_resume = token && code[0] && !force_create;
    pthread_mutex_unlock(&g_lw_lock);
    if (token && code[0] && !force_create) {
        uint8_t body[10]; lw_put32(body, token); memcpy(body + 4, code, 6);
        fprintf(stderr, "lanywhere: RESUME room %s\n", code);
        return lw_tcp_send_frame(0x06, body, sizeof body);
    }
    char join[7];
    int join_rc = code[0] ? 1 : lw_join_code(join);
    if (!code[0] && join_rc < 0) {
        // Error, not CREATE. Returning -1 fails the hello; the supervisor
        // reconnects with backoff and retries, so fixing DM_ROOM (next
        // launch) is the only way in -- no room is created meanwhile.
        fprintf(stderr, "lanywhere: ERROR DM_ROOM \"%.32s\" is not a valid 6-char room code, not creating a room\n",
                getenv("DM_ROOM") ? getenv("DM_ROOM") : "");
        return -1;
    }
    if (force_create) {
        fprintf(stderr, "lanywhere: state=recovering, CREATE fresh room (previous room/seat gone)\n");
        uint8_t body[41]; lw_put64(body, game); memcpy(body + 8, nick, 32); body[40] = 1;
        return lw_tcp_send_frame(0x01, body, sizeof body);
    }
    if (code[0] || join_rc == 1) {
        if (!code[0]) memcpy(code, join, 7);
        uint8_t body[47]; memcpy(body, code, 6); memcpy(body + 6, nick, 32);
        lw_put64(body + 38, game); body[46] = 1;   // features bit0: 10.13.0.0/16 network
        fprintf(stderr, "lanywhere: JOIN room %s as %.32s\n", code, nick);
        return lw_tcp_send_frame(0x02, body, sizeof body);
    }
    uint8_t body[41]; lw_put64(body, game); memcpy(body + 8, nick, 32); body[40] = 1;
    fprintf(stderr, "lanywhere: CREATE room as %.32s (share the logged code)\n", nick);
    return lw_tcp_send_frame(0x01, body, sizeof body);
}
static int lw_connect_tcp(const struct sockaddr_in *server, int timeout_ms) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    (void)fcntl(fd, F_SETFL, O_NONBLOCK);
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    if (connect(fd, (const struct sockaddr *)server, sizeof *server) < 0 && errno != EINPROGRESS) { close(fd); return -1; }
    struct pollfd p = {.fd = fd, .events = POLLOUT};
    int err = 0; socklen_t elen = sizeof err;
    if (poll(&p, 1, timeout_ms) <= 0 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) || err) { close(fd); return -1; }
    return fd;
}
// The 60 s seat grace ran out while we could not reconnect: identity ends here, with the
// same LDN teardown an ERROR 5 gets, instead of stale peers/vip surviving into a fresh hello.
static void lw_expire_resume(uint64_t *resume_deadline) {
    if (!*resume_deadline || net_ms() < *resume_deadline) return;
    *resume_deadline = 0;
    uint32_t peers[LW_MAX_MEMBERS], old_vip_n = g_relay_vip_n;
    char join[7]; int join_rc = lw_join_code(join); int join_intent = join_rc == 1;
    pthread_mutex_lock(&g_lw_lock);
    memcpy(peers, g_lw_member_vip, sizeof peers);
    g_lw_token = 0; g_lw_index = -1;
    memset(g_lw_member_vip, 0, sizeof g_lw_member_vip);
    if ((g_lw_was_host || !join_intent) && join_rc >= 0) { g_lw_force_create = 1; g_lw_code[0] = 0; }
    else if (join_rc < 0) { g_lw_force_create = 0; g_lw_code[0] = 0; }
    else { g_lw_force_create = 0; memcpy(g_lw_code, join, 7); }
    lw_gate_close();
    pthread_mutex_unlock(&g_lw_lock);
    fprintf(stderr, "lanywhere: resume window expired, fresh %s next\n",
            join_rc < 0 ? "hello (DM_ROOM invalid)" : join_intent ? "JOIN" : "CREATE");
    lw_notify_departure(peers, old_vip_n, 1);   // before vip clears, as in the ERROR path
    atomic_store_explicit(&g_relay_vip_n, 0, memory_order_release);
}

static int lw_has_seat(void) {
    pthread_mutex_lock(&g_lw_lock);
    int seat = g_lw_token != 0;
    pthread_mutex_unlock(&g_lw_lock);
    return seat;
}
// The wait before the next reconnect attempt, for every failure stage (resolve, UDP,
// TCP, hello, drop): with a seat held, always 2s inside the 55s resume window -- the
// old code backed resolve/connect failures off to 30s and the seat expired between
// tries. Without a seat, exponential backoff to 30s as before.
static unsigned lw_reconnect_wait(unsigned *backoff_ms, uint64_t *resume_deadline) {
    if (lw_has_seat()) {
        uint64_t now = net_ms();
        if (!*resume_deadline) *resume_deadline = now + 55000;
        if (now >= *resume_deadline) lw_expire_resume(resume_deadline);
        return 2000;
    }
    unsigned wait = *backoff_ms;
    *backoff_ms = *backoff_ms < 30000 ? *backoff_ms * 2 : 30000;
    return wait;
}
// Bounded name resolution: getaddrinfo has no timeout and a hung resolver stalled the
// supervisor past the seat grace. A numeric IPv4 server (the default) never resolves;
// a hostname resolves on a side thread the supervisor waits on for a bounded budget,
// keeping the one pending request across retries so abandoned lookups cannot pile up.
typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cond;
    int done, gai;
    struct sockaddr_in addr;
    char host[256], port[16];
} lw_resolve_req;
static void *lw_resolve_thread(void *raw) {
    lw_resolve_req *req = raw;
    struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *res = NULL;
    int gai = getaddrinfo(req->host, req->port, &hints, &res);
    pthread_mutex_lock(&req->mu);
    req->gai = gai;
    if (!gai && res) req->addr = *(struct sockaddr_in *)res->ai_addr;
    else if (!gai) req->gai = EAI_NONAME;
    req->done = 1;
    pthread_cond_broadcast(&req->cond);
    pthread_mutex_unlock(&req->mu);
    if (res) freeaddrinfo(res);
    return NULL;
}
static int lw_resolve(const char *host, const char *port, struct sockaddr_in *out,
                      lw_resolve_req **pending, int budget_ms) {
    struct in_addr numeric;
    char *end = NULL;
    long port_num = strtol(port, &end, 10);
    if (end && !*end && port_num >= 1 && port_num <= 65535 && inet_pton(AF_INET, host, &numeric) == 1) {
        memset(out, 0, sizeof *out);
        out->sin_len = sizeof *out;
        out->sin_family = AF_INET;
        out->sin_port = htons((uint16_t)port_num);
        out->sin_addr = numeric;
        return 0;
    }
    lw_resolve_req *req = *pending;
    if (!req) {
        req = calloc(1, sizeof *req);
        if (!req) return -1;
        pthread_mutex_init(&req->mu, NULL);
        pthread_cond_init(&req->cond, NULL);
        snprintf(req->host, sizeof req->host, "%s", host);
        snprintf(req->port, sizeof req->port, "%s", port);
        pthread_t th;
        if (pthread_create(&th, NULL, lw_resolve_thread, req)) {
            pthread_mutex_destroy(&req->mu);
            pthread_cond_destroy(&req->cond);
            free(req);
            return -1;
        }
        pthread_detach(th);
        *pending = req;
    }
    // Realtime on purpose: req->cond has the default CLOCK_REALTIME, unlike
    // the monotonic net_ms() deadlines everywhere else in this file.
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct timespec deadline = {.tv_sec = tv.tv_sec + budget_ms / 1000,
                                .tv_nsec = tv.tv_usec * 1000L + (long)(budget_ms % 1000) * 1000000L};
    if (deadline.tv_nsec >= 1000000000L) { deadline.tv_sec++; deadline.tv_nsec -= 1000000000L; }
    pthread_mutex_lock(&req->mu);
    while (!req->done) {
        if (pthread_cond_timedwait(&req->cond, &req->mu, &deadline) == ETIMEDOUT) break;
    }
    int done = req->done, gai = req->gai;
    if (done && !gai) *out = req->addr;
    pthread_mutex_unlock(&req->mu);
    if (!done) return -1;   // still resolving: kept in *pending, next retry waits on it again
    *pending = NULL;
    pthread_mutex_destroy(&req->mu);
    pthread_cond_destroy(&req->cond);
    free(req);
    return gai ? -1 : 0;
}
// Supervisor: owns TCP+UDP sockets, PING/REGISTER timers, reconnect with backoff. RESUME is retried
// every 2s inside the server's 60s seat grace (protocol guidance: 55s), then a fresh JOIN/CREATE.
static void *lw_supervisor_thread(void *unused) {
    (void)unused;
    char server_name[256];
    const char *env = getenv("DM_LANYWHERE_SERVER");
    snprintf(server_name, sizeof server_name, "%s", env && *env ? env : "129.38.114.182:11460");
    char *colon = strrchr(server_name, ':');
    const char *port = "11460";
    if (colon && colon[1]) { *colon = 0; port = colon + 1; }
    unsigned backoff_ms = 1000;
    uint64_t resume_deadline = 0;
    lw_resolve_req *pending_resolve = NULL;
    for (;;) {
        lw_expire_resume(&resume_deadline);
        struct sockaddr_in server;
        // 4 s resolve budget with a seat (was 2 s): the shorter budget starved slow/high-RTT links inside the grace
        if (lw_resolve(server_name, port, &server, &pending_resolve, lw_has_seat() ? 4000 : 5000)) {
            unsigned wait = lw_reconnect_wait(&backoff_ms, &resume_deadline);
            fprintf(stderr, "lanywhere: cannot resolve %s:%s, retry in %ums\n", server_name, port, wait);
            poll(NULL, 0, (int)wait);
            continue;
        }
        int udp = socket(AF_INET, SOCK_DGRAM, 0);
        int one = 1;
        if (udp < 0 || fcntl(udp, F_SETFL, O_NONBLOCK) < 0 || fcntl(udp, F_SETFD, FD_CLOEXEC) < 0 ||
            setsockopt(udp, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) < 0 ||
            connect(udp, (struct sockaddr *)&server, sizeof server) < 0) {
            int udp_err = errno;
            if (udp >= 0) close(udp);
            unsigned wait = lw_reconnect_wait(&backoff_ms, &resume_deadline);
            fprintf(stderr, "lanywhere: UDP socket failed (errno %d), retry in %ums\n", udp_err, wait);
            poll(NULL, 0, (int)wait);
            continue;
        }
        int tcp = lw_connect_tcp(&server, lw_has_seat() ? 4000 : 5000);   // as resolve above: still ~7 attempts inside the 55 s resume window
        if (tcp < 0) {
            close(udp);
            unsigned wait = lw_reconnect_wait(&backoff_ms, &resume_deadline);
            fprintf(stderr, "lanywhere: TCP connect %s:%s failed, retry in %ums\n", server_name, port, wait);
            poll(NULL, 0, (int)wait);
            continue;
        }
        pthread_mutex_lock(&g_lw_lock);
        g_lw_tcp = tcp; g_relay_sock = udp; g_relay_server = server;
        g_lw_hello_resume = 0;   // no hello on this connection yet; lw_send_hello arms it for a RESUME
        lw_gate_close();   // a fresh connection confirms nothing until its ROOM arrives
        pthread_mutex_unlock(&g_lw_lock);
        atomic_store_explicit(&g_lw_room_dead, 0, memory_order_release);   // cleared before the hello, so an ERROR reply to it still breaks the loop
        uint64_t hello_deadline = net_ms() + 10000, got_room_at = 0; int got_room = 0;
        if (lw_send_hello()) hello_deadline = net_ms();   // failed hello: reconnect at once
        else {
            pthread_mutex_lock(&g_lw_lock);
            int resume = g_lw_hello_resume;
            pthread_mutex_unlock(&g_lw_lock);
            if (resume) hello_deadline = net_ms() + 6000;   // RESUME usually answers at once; 6 s (was 3 s) tolerates a slow link while still retrying inside the grace
        }
        uint8_t buf[8192]; size_t have = 0;
        uint64_t last_ping = net_ms(), last_udp = 0;
        int alive = 1;
        while (alive) {
            if (atomic_load_explicit(&g_lw_room_dead, memory_order_acquire)) break;   // ERROR ended the session: reconnect, hello follows the recorded intent
            if (!got_room && net_ms() > hello_deadline) { fprintf(stderr, "lanywhere: no accepted ROOM before the hello deadline, reconnecting\n"); break; }
            struct pollfd pfds[2] = {{.fd = tcp, .events = POLLIN}, {.fd = udp, .events = POLLIN}};
            int r = poll(pfds, 2, 250);
            uint64_t now = net_ms();
            if (got_room_at && now - got_room_at >= 60000) backoff_ms = 1000;   // only a stable room resets backoff: ROOM->ERROR->ROOM must not cycle at 1 s
            if (now - last_ping >= 5000) { last_ping = now; if (lw_tcp_send_frame(0x05, NULL, 0)) alive = 0; }
            if (now - last_udp >= (atomic_load_explicit(&g_lw_registered, memory_order_acquire) ? 5000u : 1000u)) {
                last_udp = now;
                // REGISTER at both cadences, never KEEPALIVE alone: REGISTERED has no
                // token, so a stale one can open the gate while this token's REGISTER
                // was lost; stopping at KEEPALIVE then blackholed UDP for the session.
                // Re-REGISTERing the same {token} is idempotent and re-acks each time.
                lw_udp_send_simple(0x01);
            }
            if (r < 0) { if (errno == EINTR) continue; break; }
            if (pfds[1].revents & POLLIN) {
                uint8_t pkt[2048];
                for (int k = 0; k < 64; k++) {
                    ssize_t got = recv(udp, pkt, sizeof pkt, MSG_DONTWAIT);
                    if (got < 0) break;
                    lw_on_udp(pkt, (size_t)got);
                }
            }
            if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
                ssize_t got = recv(tcp, buf + have, sizeof buf - have, MSG_DONTWAIT);
                if (got == 0 || (got < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) break;
                if (got > 0) {
                    have += (size_t)got;
                    size_t off = 0;
                    while (have - off >= 3) {
                        unsigned flen = lw_get16(buf + off);   // bytes after the length field
                        if (flen < 1 || flen > LW_TCP_MAX_FRAME) { alive = 0; break; }
                        if (have - off < 2 + flen) break;
                        uint8_t ftype = buf[off + 2];
                        int accepted_room = lw_on_tcp_frame(ftype, buf + off + 3, flen - 1);
                        // Only an accepted ROOM joins: a rejected one leaves the hello
                        // and resume deadlines running. ERROR ends the session: frames
                        // after it in this stream are not dispatched at all.
                        if (ftype == 0x81 && accepted_room) { got_room = 1; got_room_at = net_ms(); resume_deadline = 0; }
                        off += 2 + flen;
                        if (ftype == 0x85 || atomic_load_explicit(&g_lw_room_dead, memory_order_acquire)) { alive = 0; break; }
                    }
                    memmove(buf, buf + off, have - off); have -= off;
                    if (have == sizeof buf) break;   // unparseable stream
                }
            }
        }
        {   // A transient TCP drop with a live seat keeps members/vip/LDN state for RESUME
            // (LDN sends stay gated by g_lw_registered); only an ended identity notifies peers.
            uint32_t peers[LW_MAX_MEMBERS], old_vip_n = g_relay_vip_n;
            pthread_mutex_lock(&g_lw_lock);
            memcpy(peers, g_lw_member_vip, sizeof peers);
            int identity_ends = !g_lw_token;
            if (identity_ends) memset(g_lw_member_vip, 0, sizeof g_lw_member_vip);
            lw_gate_close();   // gate closes with the connection, seat retained or not
            pthread_mutex_unlock(&g_lw_lock);
            if (identity_ends) lw_notify_departure(peers, old_vip_n, 0);   // ERROR/expiry already sent the self teardown
        }
        pthread_mutex_lock(&g_lw_lock);
        if (g_lw_tcp == tcp) g_lw_tcp = -1;
        if (g_relay_sock == udp) g_relay_sock = -1;
        uint32_t token = g_lw_token;
        pthread_mutex_unlock(&g_lw_lock);
        close(tcp); close(udp);
        unsigned wait_ms = lw_reconnect_wait(&backoff_ms, &resume_deadline);
        token = lw_has_seat();   // expiry inside the helper may have ended the identity
        int retry_wait = atomic_exchange_explicit(&g_lw_retry_wait_ms, 0, memory_order_acq_rel);
        if (retry_wait > 0 && (unsigned)retry_wait > wait_ms) wait_ms = (unsigned)retry_wait;
        fprintf(stderr, "lanywhere: control connection lost, reconnect in %ums%s\n", wait_ms, token ? " (RESUME)" : "");
        poll(NULL, 0, (int)wait_ms);
    }
    return NULL;
}
static int lw_start_internal(void) {
    lw_seed_launcher_seat();   // seat known before the supervisor's first resolve/connect, so its backoff/grace handling applies
    pthread_mutex_lock(&g_lw_lock);
    if (g_lw_started) { pthread_mutex_unlock(&g_lw_lock); return g_relay_vip_n ? 0 : -1; }
    g_lw_started = 1;
    pthread_mutex_unlock(&g_lw_lock);
    pthread_t th;
    if (pthread_create(&th, NULL, lw_supervisor_thread, NULL)) { pthread_mutex_lock(&g_lw_lock); g_lw_started = 0; pthread_mutex_unlock(&g_lw_lock); return -1; }
    pthread_detach(th);
    return g_relay_vip_n ? 0 : -1;   // supervisor started is not joined: no false success before a ROOM assigns the vip
}

// Retire the plain-relay socket/threads and reconnect via a starter thread.
// Guarded by generation + published-fd identity under g_relay_lock, so a
// stale thread from a superseded start can never retire its replacement.
// reroll_vip additionally ends the LDN identity built on the old vip (the
// same departure notice a LANywhere seat loss sends) and clears the vip so
// the starter derives a fresh one; re-rolls are capped and spaced.
//
// Ordering is the fix for three races the previous version had:
//  1. Claim first (g_relay_restarting): a guest dm_relay_start in the teardown
//     window used to capture the old vip, become the starter, and make this
//     restart's starter bail as "already starting" -- keepalive then
//     registered the old vip while recv/guest used the new one.
//  2. Notify LDN before retiring anything: the departure notice makes LDN
//     send Disconnects to its stations, which needs the relay socket open,
//     the seen[] roster intact, and the old vip still current (LDN tells
//     self from a peer by it). Closing/clearing first made it unsendable.
//  3. Retire atomically under the lock (gen, socket, seen, vip) and reserve
//     g_relay_starting for the starter spawned below, so no guest start can
//     slip between the vip clearing and the starter claiming the slot.
static void relay_restart(int reroll_vip, int gen, int main_fd) {
    uint32_t old_vip_n = 0;
    pthread_mutex_lock(&g_relay_lock);
    if (lw_mode() || g_relay_restarting ||
        gen != atomic_load_explicit(&g_relay_thread_gen, memory_order_acquire) ||
        g_relay_sock != main_fd) {
        pthread_mutex_unlock(&g_relay_lock);
        return;
    }
    if (reroll_vip) {
        uint64_t now = net_ms();
        if (atomic_load_explicit(&g_relay_rerolls, memory_order_relaxed) >= 3 ||
            (g_relay_last_reroll && now - g_relay_last_reroll < 20000)) {
            pthread_mutex_unlock(&g_relay_lock);
            fprintf(stderr, "relay: vip collision persists but re-roll budget spent, keeping vip\n");
            return;
        }
        atomic_fetch_add_explicit(&g_relay_rerolls, 1, memory_order_relaxed);
        g_relay_last_reroll = now;
        old_vip_n = g_relay_vip_n;
        g_relay_vip_epoch++;
    }
    g_relay_restarting = 1;   // claim: guest starts bail until the starter below owns g_relay_starting
    pthread_mutex_unlock(&g_relay_lock);
    fprintf(stderr, "relay: %s, reconnecting\n", reroll_vip ? "vip collision, re-rolling vip" : "connection lost");
    if (old_vip_n) lw_deliver_ldn(old_vip_n, 5, NULL, 0);   // socket/seen/vip still intact: LDN can notify its stations
    pthread_mutex_lock(&g_relay_lock);
    atomic_fetch_add_explicit(&g_relay_thread_gen, 1, memory_order_acq_rel);   // retire recv/keepalive threads
    if (g_relay_sock >= 0) close(g_relay_sock);
    g_relay_sock = -1;
    g_relay_last_try = 0;   // reconnect now, not after the failure throttle
    atomic_store_explicit(&g_relay_collision_count, 0, memory_order_relaxed);
    if (reroll_vip) {
        for (int i = 0; i < 16; i++) atomic_store_explicit(&g_relay_seen[i], 0, memory_order_relaxed);
        atomic_store_explicit(&g_relay_bcast_n, 0, memory_order_release);
        atomic_store_explicit(&g_relay_vip_n, 0, memory_order_release);   // cleared with the socket, under the claim: no starter can capture the old vip
    }
    g_relay_starting = 1;   // reserved for the starter spawned below
    g_relay_restarting = 0;
    pthread_mutex_unlock(&g_relay_lock);
    pthread_t th;
    for (int attempt = 0; attempt < 5; attempt++) {
        if (!pthread_create(&th, NULL, relay_starter_thread, (void *)(intptr_t)1)) {
            pthread_detach(th);
            return;   // the starter retries resolve/connect/thread failures itself
        }
        poll(NULL, 0, 200);
    }
    // Spawn kept failing: release the reservation so a later guest call can start.
    pthread_mutex_lock(&g_relay_lock);
    g_relay_starting = 0;
    pthread_mutex_unlock(&g_relay_lock);
    fprintf(stderr, "relay: reconnect starter spawn failed, next socket call retries\n");
}

static int relay_start_internal_reserved(int reserved) {   // no mode check (see dm_relay_send_udp note)
    if (g_net_mode == DM_NET_LANYWHERE) return lw_start_internal();
    pthread_mutex_lock(&g_relay_lock);
    if (g_relay_restarting && !reserved) {
        pthread_mutex_unlock(&g_relay_lock);
        return -1;   // teardown claimed: capturing the old vip/socket here raced the re-roll (see relay_restart)
    }
    relay_compute_vip();
    if (g_relay_sock >= 0) {
        if (reserved) g_relay_starting = 0;   // reservation consumed; a socket is already published
        pthread_mutex_unlock(&g_relay_lock);
        return 0;
    }
    uint64_t now = net_ms();
    if ((!reserved && g_relay_starting) || (g_relay_last_try && now - g_relay_last_try < 3000)) {
        if (reserved) g_relay_starting = 0;   // throttled despite the reservation: release it, the starter loop retries
        pthread_mutex_unlock(&g_relay_lock);
        return -1;   // another starter is resolving off-lock, or a recent failure is throttled
    }
    g_relay_starting = 1;
    int gen = atomic_fetch_add_explicit(&g_relay_thread_gen, 1, memory_order_acq_rel) + 1;
    g_relay_last_try = now;
    uint32_t vip_n = g_relay_vip_n, bcast_n = g_relay_bcast_n;
    pthread_mutex_unlock(&g_relay_lock);
    // DNS, connect and thread creation all happen off g_relay_lock: holding it across
    // getaddrinfo stalled dm_relay_vip() and every guest socket call behind a slow resolver.
    char server[256];
    const char *env = getenv("DM_RELAY_SERVER");
    snprintf(server, sizeof server, "%s", env && *env ? env : "switch.lan-play.com:11451");
    char *colon = strrchr(server, ':');
    const char *port = "11451";
    if (colon && colon[1]) { *colon = 0; port = colon + 1; }
    struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_DGRAM}, *res = NULL;
    int gai = getaddrinfo(server, port, &hints, &res);
    struct sockaddr_in server_addr = {0};
    int fd = -1;
    if (gai || !res) {
        fprintf(stderr, "relay: cannot resolve %s:%s (%s)\n", server, port, gai_strerror(gai));
    } else {
        server_addr = *(struct sockaddr_in *)res->ai_addr;
        fd = socket(AF_INET, SOCK_DGRAM, 0);
        int one = 1;
        if (fd < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 ||
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) < 0 ||
            connect(fd, (struct sockaddr *)&server_addr, sizeof server_addr) < 0) {
            fprintf(stderr, "relay: socket/connect to %s:%s failed (errno %d)\n", server, port, errno);
            if (fd >= 0) close(fd);
            fd = -1;
        }
    }
    if (res) freeaddrinfo(res);
    relay_thread_arg *recv_arg = NULL, *keep_arg = NULL;
    pthread_t th;
    int ok = 0, ok2 = 0;
    if (fd >= 0) {
        // Zeroed args with fd = -1 from the start: a partial allocation failure must
        // never read garbage ->fd/->buf in the cleanup below (arbitrary close/free),
        // and the receive buffer is freed exactly once on every path that keeps it.
        recv_arg = calloc(1, sizeof *recv_arg);
        keep_arg = calloc(1, sizeof *keep_arg);
        uint8_t *buf = malloc(65536);
        if (recv_arg) recv_arg->fd = -1;
        if (keep_arg) keep_arg->fd = -1;
        if (recv_arg && keep_arg && buf) {
            *recv_arg = (relay_thread_arg){.fd = dup(fd), .gen = gen, .main_fd = fd, .buf = buf};
            buf = NULL;   // owned by recv_arg (and its thread, once started)
            *keep_arg = (relay_thread_arg){.fd = dup(fd), .gen = gen, .main_fd = fd, .vip_n = vip_n, .bcast_n = bcast_n};
            if (recv_arg->fd >= 0 && keep_arg->fd >= 0) {
                ok = pthread_create(&th, NULL, relay_recv_thread, recv_arg) == 0;
                if (ok) { pthread_detach(th); recv_arg = NULL; }
                ok2 = ok && pthread_create(&th, NULL, relay_keepalive_thread, keep_arg) == 0;
                if (ok2) { pthread_detach(th); keep_arg = NULL; }
            }
        }
        if (!ok || !ok2) {
            // Never publish a socket whose threads failed: that state was sticky (later
            // calls saw g_relay_sock >= 0 and returned success with nobody receiving).
            // Retire any thread that did start so its dup cannot compete with a retry.
            atomic_fetch_add_explicit(&g_relay_thread_gen, 1, memory_order_acq_rel);
            if (recv_arg) { if (recv_arg->fd >= 0) close(recv_arg->fd); free(recv_arg->buf); free(recv_arg); }
            if (keep_arg) { if (keep_arg->fd >= 0) close(keep_arg->fd); free(keep_arg); }
            free(buf);
            close(fd);
            fd = -1;
            fprintf(stderr, "relay: thread start failed, will retry\n");
        }
    }
    pthread_mutex_lock(&g_relay_lock);
    g_relay_starting = 0;
    if (fd >= 0 && (gen != atomic_load_explicit(&g_relay_thread_gen, memory_order_acquire) ||
                    vip_n != (uint32_t)g_relay_vip_n)) {
        // Superseded while resolving (a restart retired this attempt, or the vip
        // was re-rolled): publishing would register a dead identity. Retire the
        // threads just spawned and let the starter loop retry on the fresh vip.
        atomic_fetch_add_explicit(&g_relay_thread_gen, 1, memory_order_acq_rel);
        close(fd);
        fd = -1;
        fprintf(stderr, "relay: start superseded before publish, will retry\n");
    }
    if (fd >= 0) {
        g_relay_server = server_addr; g_relay_sock = fd;
        atomic_store_explicit(&g_relay_collision_count, 0, memory_order_relaxed);
    }
    pthread_mutex_unlock(&g_relay_lock);
    if (fd < 0) return -1;
    char vip[INET_ADDRSTRLEN], srv[INET_ADDRSTRLEN];
    struct in_addr a = {.s_addr = vip_n}, b = {.s_addr = server_addr.sin_addr.s_addr};
    fprintf(stderr, "relay: vip %s/24 via %s:%s (%s:%u) threads %d/%d\n",
            inet_ntop(AF_INET, &a, vip, sizeof vip) ? vip : "?", server, port,
            inet_ntop(AF_INET, &b, srv, sizeof srv) ? srv : "?", (unsigned)ntohs(server_addr.sin_port), ok, ok2);
    return 0;
}
int dm_relay_start(void) {
    if (!dm_net_relay_enabled()) return -1;
    int rc = relay_start_internal();
    if (lw_mode() && !g_relay_vip_n) {
        // vip is server-assigned: wait briefly for ROOM so ipconfig/LDN see the real address.
        // Throttled to once per 30s so socket creation does not stall repeatedly while the server is down.
        uint64_t now = net_ms();
        pthread_mutex_lock(&g_lw_lock);
        int wait = !g_lw_last_wait || now - g_lw_last_wait >= 30000;
        if (wait) g_lw_last_wait = now;
        pthread_mutex_unlock(&g_lw_lock);
        if (wait) for (int i = 0; i < 60 && !g_relay_vip_n; i++) poll(NULL, 0, 50);   // up to 3s, once per 30s: a longer stall froze socket creation at startup
    }
    if (!lw_mode()) return rc;   // plain relay: vip is derived locally even when the server is unreachable, so vip-known was false success; rc is 0 only with a published socket
    return g_relay_vip_n ? 0 : (rc ? rc : -1);   // started-but-not-joined is not success
}

// ---------- LAN interface and on-link admission helpers (used when dm_net_lan_isolated() holds) ----------
static int net_loopback(uint32_t addr) { return (ntohl(addr) >> 24) == 127; }
// lo0's index never changes, and if_nametoindex walks every interface: loopback traffic looks it up once
static unsigned net_lo0(void) {
    static _Atomic unsigned index;
    unsigned i = atomic_load_explicit(&index, memory_order_relaxed);
    if (!i) { i = if_nametoindex("lo0"); atomic_store_explicit(&index, i, memory_order_relaxed); }
    return i;
}
static int net_lan_name(const char *name) {
    return name && strncmp(name, "pdp", 3) && strncmp(name, "utun", 4) && strncmp(name, "ipsec", 5) &&
        strncmp(name, "awdl", 4) && strncmp(name, "llw", 3);
}
// Interface snapshot cache: LAN recv/send hold g_net_lock across admission checks
// that used to call getifaddrs (a full interface walk) under it, stalling every
// guest socket call. Lookups now only copy this snapshot (g_ifcache_lock is held
// for the copy/publish alone, never across getifaddrs/if_nametoindex), so a lookup
// under g_net_lock can never wait on an interface walk. Refresh is single-flight,
// builds into a local array unlocked, and publishes briefly; callers refresh
// before taking g_net_lock (recv/send) or at unlocked entry points (bind/connect/
// accept/wait/send resolution/ipconfig), never from a snapshot lookup itself.
typedef struct { unsigned index, flags; uint32_t ip, mask; char name[IF_NAMESIZE]; } net_if_ent;
enum { NET_IFCACHE_MAX = 64 };
static net_if_ent g_ifcache[NET_IFCACHE_MAX];
static int g_ifcache_n;
static uint64_t g_ifcache_at;
static uint64_t g_ifcache_fail_at;   // last getifaddrs failure: throttles retries without marking the snapshot fresh
static pthread_mutex_t g_ifcache_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_ifcache_refreshing;
static void net_ifcache_refresh(void) {
    uint64_t now = net_ms();
    pthread_mutex_lock(&g_ifcache_lock);
    int fresh = (g_ifcache_at && now - g_ifcache_at < 250) ||
                (g_ifcache_fail_at && now - g_ifcache_fail_at < 250);
    int populated = g_ifcache_at != 0;
    pthread_mutex_unlock(&g_ifcache_lock);
    if (fresh) return;
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_ifcache_refreshing, &expected, 1,
                                                 memory_order_acq_rel, memory_order_relaxed)) {
        // Another thread is walking interfaces unlocked. With a snapshot already
        // published, use it (at most one refresh stale) rather than stall; only a
        // never-populated cache waits, bounded, and only here -- refresh callers
        // never hold g_net_lock, snapshot lookups under it never call this.
        for (int i = 0; !populated && i < 100 &&
                        atomic_load_explicit(&g_ifcache_refreshing, memory_order_acquire); i++)
            poll(NULL, 0, 1);
        return;
    }
    // Re-check under the single-flight claim: a refresh may have just published.
    now = net_ms();
    pthread_mutex_lock(&g_ifcache_lock);
    fresh = (g_ifcache_at && now - g_ifcache_at < 250) ||
            (g_ifcache_fail_at && now - g_ifcache_fail_at < 250);
    pthread_mutex_unlock(&g_ifcache_lock);
    if (!fresh) {
        struct ifaddrs *list = NULL;
        net_if_ent built[NET_IFCACHE_MAX];
        int n = -1;   // -1: getifaddrs failed, keep the previous snapshot
        if (!getifaddrs(&list)) {
            n = 0;
            // Two passes so truncation at NET_IFCACHE_MAX drops tunnel/cellular
            // entries before LAN-eligible ones: iOS lists many pdp/utun/awdl
            // addresses, and the Wi-Fi entry the admission checks need could
            // fall past the cap and silently vanish (fail-closed for peers,
            // and the directed-broadcast/local checks with it).
            for (int pass = 0; pass < 2 && n < NET_IFCACHE_MAX; pass++)
            for (const struct ifaddrs *q = list; q && n < NET_IFCACHE_MAX; q = q->ifa_next) {
                if (!q->ifa_addr || q->ifa_addr->sa_family != AF_INET || !q->ifa_name) continue;
                unsigned need = IFF_UP | IFF_RUNNING | IFF_BROADCAST;
                int lan_eligible = (q->ifa_flags & need) == need &&
                    !(q->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT)) && net_lan_name(q->ifa_name);
                if ((pass == 0) != lan_eligible) continue;
                net_if_ent *e = &built[n++];
                e->index = if_nametoindex(q->ifa_name);
                e->flags = q->ifa_flags;
                e->ip = ((const struct sockaddr_in *)q->ifa_addr)->sin_addr.s_addr;
                e->mask = q->ifa_netmask && q->ifa_netmask->sa_family == AF_INET
                    ? ((const struct sockaddr_in *)q->ifa_netmask)->sin_addr.s_addr : 0;
                snprintf(e->name, sizeof e->name, "%s", q->ifa_name);
            }
            freeifaddrs(list);
        }
        pthread_mutex_lock(&g_ifcache_lock);   // publish only: no walk under this lock
        now = net_ms();
        if (n >= 0) {
            memcpy(g_ifcache, built, (size_t)n * sizeof *built); g_ifcache_n = n;
            g_ifcache_at = now ? now : 1;
            g_ifcache_fail_at = 0;
        } else {
            // Failure keeps the previous snapshot but does not refresh its
            // timestamp: stamping it fresh made a stale (or empty) snapshot
            // authoritative for another window and hid the failure. The
            // fail stamp only throttles the retry to the same 250 ms cadence.
            g_ifcache_fail_at = now ? now : 1;
        }
        pthread_mutex_unlock(&g_ifcache_lock);
    }
    atomic_store_explicit(&g_ifcache_refreshing, 0, memory_order_release);
}
static int net_if_snapshot(net_if_ent out[NET_IFCACHE_MAX]) {
    // Copy only, never refresh: this runs under g_net_lock on admission paths, and
    // refreshing here (or waiting on a refresh) would put getifaddrs back under it.
    pthread_mutex_lock(&g_ifcache_lock);
    int n = g_ifcache_n;
    memcpy(out, g_ifcache, (size_t)n * sizeof *out);
    pthread_mutex_unlock(&g_ifcache_lock);
    return n;
}
static int net_lan_address(const net_if_ent *e) {
    unsigned need = IFF_UP | IFF_RUNNING | IFF_BROADCAST;
    return (e->flags & need) == need &&
        !(e->flags & (IFF_LOOPBACK | IFF_POINTOPOINT)) && net_lan_name(e->name);
}
// Exact local addresses are used for bind and for revalidating a connected socket's source.
// Directed broadcasts are recognized from current interfaces, including ones other than nifm's.
static unsigned net_local_interface(uint32_t addr, int directed) {
    if (!addr) return 0;
    if (net_loopback(addr)) return directed ? 0 : net_lo0();
    if (dm_net_relay_enabled())   // virtual interface sentinel 1; real interface addresses are not guest-bindable
        return (!directed && addr == dm_relay_vip()) || (directed && addr == dm_relay_broadcast()) ? 1 : 0;
    net_if_ent ifs[NET_IFCACHE_MAX];
    int nifs = net_if_snapshot(ifs);
    for (int i = 0; i < nifs; i++) {
        const net_if_ent *e = &ifs[i];
        // Internet mode may bind the VPN address the game was given; directed broadcasts stay LAN-only.
        int eligible = net_lan_address(e) || (!directed && dm_net_internet_enabled() &&
            (e->flags & IFF_UP) && !(e->flags & IFF_LOOPBACK));
        if (!eligible) continue;
        uint32_t ip = e->ip;
        if (directed) {
            if (!e->mask || ntohl(~e->mask) <= 1) continue;
            ip |= ~e->mask;
        }
        if (ip == addr) return e->index;
    }
    return 0;
}
static int net_broadcast_addr(uint32_t addr) {
    return addr == INADDR_BROADCAST || net_local_interface(addr, 1);
}
// Pure-C fallback for on-link peer interface lookup when no LAN discovery hooks are registered (e.g. unit tests or bare host).
// Excludes multicast, zero, broadcast, this device's own eligible addresses, and subnet network/broadcast addresses; prefers longest prefix.
static unsigned net_peer_interface_scan(uint32_t addr) {
    uint32_t host = ntohl(addr);
    if (!addr || addr == INADDR_BROADCAST || (host >> 28) == 0xe) return 0;
    net_if_ent ifs[NET_IFCACHE_MAX];
    int nifs = net_if_snapshot(ifs);
    unsigned best = 0;
    uint32_t best_mask = 0;
    for (int i = 0; i < nifs; i++) {
        const net_if_ent *e = &ifs[i];
        if (!net_lan_address(e)) continue;
        if (e->ip == addr) return 0;   // our own address is not a peer
        uint32_t mask = e->mask;
        uint32_t hmask = ntohl(mask);
        if (!mask || (~hmask) <= 1) continue;
        if ((addr & mask) != (e->ip & mask)) continue;
        if (addr == (e->ip & mask) || addr == (e->ip | ~mask)) continue;
        if (!best || hmask > best_mask) { best = e->index; best_mask = hmask; }
    }
    return best;
}
// DM_NETWORK=internet: typed DM_LAN_PEERS are the only off-subnet destinations admitted. Parsed once from the
// environment (the launcher copies its saved field there before launch, as in LAN mode).
static uint32_t g_manual_peers[DM_NET_LAN_PEER_CAP];
static size_t g_nmanual_peers;
static pthread_once_t g_manual_once = PTHREAD_ONCE_INIT;
static void net_parse_manual_peers(void) {
    const char *s = getenv("DM_LAN_PEERS");
    if (!s) return;
    char buf[256]; snprintf(buf, sizeof buf, "%s", s);
    char *save = NULL;
    for (char *tok = strtok_r(buf, ",; \t", &save); tok && g_nmanual_peers < DM_NET_LAN_PEER_CAP;
         tok = strtok_r(NULL, ",; \t", &save)) {
        struct in_addr a;
        if (inet_pton(AF_INET, tok, &a) != 1) continue;
        uint32_t host = ntohl(a.s_addr);
        if (!host || (host >> 24) == 127 || (host >> 28) == 0xe || a.s_addr == INADDR_BROADCAST) continue;
        int seen = 0;
        for (size_t i = 0; i < g_nmanual_peers; i++) if (g_manual_peers[i] == a.s_addr) seen = 1;
        if (!seen) g_manual_peers[g_nmanual_peers++] = a.s_addr;
    }
}
static int net_manual_peer(uint32_t addr) {
    if (!dm_net_internet_enabled()) return 0;
    pthread_once(&g_manual_once, net_parse_manual_peers);
    for (size_t i = 0; i < g_nmanual_peers; i++) if (g_manual_peers[i] == addr) return 1;
    return 0;
}
// Egress interface toward a routable peer: a UDP connect sends nothing and leaves the route's source address
// on the socket; that source's interface (Wi-Fi, Ethernet, or a VPN utun) is the scope admission checks use.
static unsigned net_route_interface(uint32_t addr) {
    int s = socket(AF_INET, SOCK_DGRAM, 0); if (s < 0) return 0;
    struct sockaddr_in to = {.sin_len = sizeof to, .sin_family = AF_INET, .sin_port = htons(11452)}, me = {0};
    to.sin_addr.s_addr = addr;
    socklen_t n = sizeof me; uint32_t source = 0;
    if (!connect(s, (struct sockaddr *)&to, sizeof to) && !getsockname(s, (struct sockaddr *)&me, &n) &&
        me.sin_family == AF_INET) source = me.sin_addr.s_addr;
    close(s);
    if (!source || source == addr) return 0;
    net_if_ent ifs[NET_IFCACHE_MAX];
    int nifs = net_if_snapshot(ifs);
    for (int i = 0; i < nifs; i++)
        if ((ifs[i].flags & IFF_UP) && ifs[i].ip == source) return ifs[i].index;
    return 0;
}
// The interface traffic with addr uses in LAN mode: lo0 for loopback, otherwise the registered discovery hook's snapshot (or getifaddrs fallback).
// 0 when addr is no direct LAN peer (off-subnet, own LAN address, broadcast, multicast).
static unsigned net_peer_interface(uint32_t addr) {
    if (net_loopback(addr)) return net_lo0();
    if (dm_net_relay_enabled()) {
        return relay_dst_host(addr) && addr != dm_relay_vip() ? 1 : 0;   // /16 LANywhere hosts may end in .0/.255; only network/broadcast are excluded
    }
    if (net_manual_peer(addr)) return net_route_interface(addr);
    const dm_lan_hooks_t *h = net_lan_hooks();
    if (h && h->peer_interface) return h->peer_interface(addr);
    return net_peer_interface_scan(addr);
}
static size_t net_peer_addresses(uint32_t *out, size_t capacity) {
    if (dm_net_relay_enabled()) return 0;   // no discovery roster; relay broadcast reaches the room
    const dm_lan_hooks_t *h = net_lan_hooks();
    return h && h->peer_addresses ? h->peer_addresses(out, capacity) : 0;
}
// Merge discovered/manual LAN peers with active LDN room members (deduplicated) for UDP broadcast fanout.
static size_t net_fanout_peers(uint32_t *out, size_t capacity) {
    size_t n = net_peer_addresses(out, capacity);
    dm_ldn_peers_fn fn = atomic_load_explicit(&g_ldn_peers, memory_order_acquire);
    if (!fn || n >= capacity) return n;
    uint32_t extra[DM_NET_LAN_PEER_CAP];
    size_t m = fn(extra, DM_NET_LAN_PEER_CAP);
    for (size_t i = 0; i < m && n < capacity; i++) {
        uint32_t ip = extra[i];
        if (!ip) continue;
        int dup = 0;
        for (size_t j = 0; j < n; j++) if (out[j] == ip) { dup = 1; break; }
        if (!dup) out[n++] = ip;
    }
    return n;
}
unsigned dm_net_lan_peer_interface(uint32_t network_order_addr) { net_ifcache_refresh(); return net_peer_interface(network_order_addr); }
size_t dm_net_lan_peer_addresses(uint32_t *out, size_t capacity) { return net_peer_addresses(out, capacity); }
static int net_set_scope(int fd, net_slot *s, unsigned index) {
    if (s->scope == index) return 0;
    // Internet mode records the scope for admission checks but lets routing choose egress (VPN tunnel).
    if (!dm_net_internet_enabled() && !dm_net_relay_enabled() && setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, sizeof index) < 0) return errno;
    s->scope = index;
    return 0;
}
static uint32_t net_source(int fd) {
    struct sockaddr_in local = {0};
    socklen_t n = sizeof local;
    return getsockname(fd, (struct sockaddr *)&local, &n) ? 0 : local.sin_addr.s_addr;
}
static int net_native_onlink(const net_slot *s) { return s->scope && net_peer_interface(s->conn_addr) == s->scope; }

// The native descriptor is always non-blocking: guest blocking calls wait here, in slices, with the guest core released (dm_thread_native_wait), as main's offline waits do.
// Every socket gets SO_NOSIGPIPE: Darwin has no MSG_NOSIGNAL, and a send to a peer that closed would otherwise raise SIGPIPE and end the process instead of returning EPIPE.
// In LAN mode, IP_TTL=1 caps egress to a single hop and IP_RECVPKTINFO delivers each UDP datagram's arrival interface for admission.
static int net_register_slot(int fd, net_slot s) {
    int one = 1, lan = dm_net_lan_isolated();
    if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) < 0 ||
        (lan && !dm_net_internet_enabled() && !dm_net_relay_enabled() && s.type != NET_EVENT && setsockopt(fd, IPPROTO_IP, IP_TTL, &one, sizeof one) < 0) ||
        (lan && !dm_net_relay_enabled() && s.type == 2 && setsockopt(fd, IPPROTO_IP, IP_RECVPKTINFO, &one, sizeof one) < 0)) {
        int e = errno; close(fd); return net_error(net_errno(e));
    }
    dm_host_mutex_lock(&g_net_lock);
    int i = 0; while (i < NET_SLOTS && g_net[i].used) i++;
    if (i < NET_SLOTS) {
        s.native = fd; s.used = 1; s.generation = g_net[i].generation + 1;
        s.send_ms = -1; s.recv_ms = -1;
        g_net[i] = s;
    }
    pthread_mutex_unlock(&g_net_lock);
    if (i == NET_SLOTS) { close(fd); return net_error(24); }   // EMFILE
    return DM_NET_FD_BASE + i;
}
static int net_register(int fd, int type, int nonblock) {
    return net_register_slot(fd, (net_slot){.type = type, .nonblock = nonblock, .peer = -1, .ttl = 64});
}
// Returns 0 when ready or a Horizon errno without setting the caller's errno (a partial MSG_WAITALL receive returns what it already read without clobbering errno)
static int net_wait(const net_ref *r, short events, int64_t timeout, uint64_t start) {
    int lan = dm_net_lan_isolated();
    for (;;) {
        if (lan && r->type != NET_EVENT) {
            dm_host_mutex_lock(&g_net_lock);
            net_slot *s = &g_net[r->slot];
            int live = s->used && s->generation == r->generation;
            net_connection conn = live ? s->connection : NET_UNCONNECTED;
            uint32_t conn_addr = live ? s->conn_addr : 0;
            unsigned scope = live ? s->scope : 0;
            pthread_mutex_unlock(&g_net_lock);
            if (!live) return 9;
            net_ifcache_refresh();   // unlocked: the peer lookup below only copies the snapshot
            if (conn == NET_NATIVE_PEER && (!scope || net_peer_interface(conn_addr) != scope)) return 101;   // ENETUNREACH
        } else if (!net_live(r)) return 9;
        int slice = NET_SLICE_MS;
        if (timeout >= 0) {
            uint64_t elapsed = net_ms() - start;
            if (elapsed >= (uint64_t)timeout) return 11;
            if ((uint64_t)slice > (uint64_t)timeout - elapsed) slice = (int)((uint64_t)timeout - elapsed);
        }
        struct pollfd p = {.fd = r->fd, .events = events};
        dm_thread_native_wait(1); int count = poll(&p, 1, slice), err = errno; dm_thread_native_wait(0);
        if (count < 0 && err == EINTR) continue;   // the host's pause and lifecycle signals are not the guest's interrupts
        if (count < 0) { int e = net_errno(err); return e ? e : 5; }
        if (!net_live(r)) return 9;
        if (count) return 0;
    }
}

static int net_addr_in(const void *p, unsigned n, struct sockaddr_in *out) {
    if (!p) return net_error(14);
    if (n < sizeof(nx_addr)) return net_error(22);
    nx_addr a; memcpy(&a, p, sizeof a);
    if (a.family != 2) return net_error(97);   // EAFNOSUPPORT
    // The length byte inside the sockaddr is not validated, as Horizon's bsd service (FreeBSD's bind/connect) takes the caller's length argument and ignores sa_len:
    // Portal 2's engine binds a sockaddr_in whose sin_len is an uninitialized stack byte (0x80 on the run that crashed), which real hardware accepts
    memset(out, 0, sizeof *out); out->sin_len = sizeof *out; out->sin_family = AF_INET;
    out->sin_port = a.port; out->sin_addr.s_addr = a.address; return 0;
}
// Copies at most the caller's capacity and returns the full length, as BSD does for a short buffer
static void net_addr_out(void *p, unsigned *n, const struct sockaddr_in *in) {
    if (!p || !n) return;
    nx_addr a = {.len = sizeof a, .family = 2, .port = in->sin_port, .address = in->sin_addr.s_addr};
    unsigned count = *n < sizeof a ? *n : (unsigned)sizeof a; memcpy(p, &a, count); *n = sizeof a;
}

int dm_net_socket(int family, int type, int protocol) {
    if (family != 2) return net_error(97);
    unsigned flags = (unsigned)type & ~0xfu; int base = type & 0xf;
    if (flags & ~(unsigned)(NX_SOCK_NONBLOCK | NX_SOCK_CLOEXEC)) return net_error(22);
    if (base != 1 && base != 2) return net_error(94);   // ESOCKTNOSUPPORT: SOCK_STREAM and SOCK_DGRAM only
    if (protocol && protocol != (base == 1 ? 6 : 17)) return net_error(93);
    if (dm_net_relay_enabled()) {
        (void)dm_relay_start();
        if (base == 2) {   // virtual UDP: wakeup socketpair + RX queue, datagrams ride the relay
            int pair[2], one = 1;
            if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) < 0) return net_error(net_errno(errno));
            if (fcntl(pair[1], F_SETFL, O_NONBLOCK) < 0 || fcntl(pair[1], F_SETFD, FD_CLOEXEC) < 0 ||
                setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) < 0) {
                int e = errno; close(pair[0]); close(pair[1]); return net_error(net_errno(e));
            }
            int guest = net_register_slot(pair[0], (net_slot){.type = 2, .nonblock = !!(flags & NX_SOCK_NONBLOCK),
                .peer = pair[1], .ttl = 64, .relay = 1});
            if (guest < 0) close(pair[1]);
            return guest;
        }
    }
    int fd = socket(AF_INET, base == 1 ? SOCK_STREAM : SOCK_DGRAM, protocol), err = errno;
    return fd < 0 ? net_error(net_errno(err)) : net_register(fd, base, !!(flags & NX_SOCK_NONBLOCK));
}
int dm_net_close(int guest) {
    if (!dm_net_owns(guest)) return net_error(9);
    int slot = guest - DM_NET_FD_BASE;
    dm_host_mutex_lock(&g_net_lock);
    if (!g_net[slot].used) { pthread_mutex_unlock(&g_net_lock); return net_error(9); }
    relay_queue_clear_locked(&g_net[slot]);
    int fd = g_net[slot].native, peer = g_net[slot].peer; g_net[slot].used = 0;
    pthread_mutex_unlock(&g_net_lock);
    if (peer >= 0) close(peer);   // an event descriptor's write end
    // shutdown reaches the socket under every duplicate: a TCP waiter on another thread wakes now rather than at its next slice
    shutdown(fd, SHUT_RDWR); int result = close(fd), err = errno;
    return net_host_result(result, err);
}
// nn::ssl's Connection runs TLS on a duplicate of the socket's native descriptor, so a Close on another thread never closes a descriptor TLS is using, and Destroy closes
// the guest's socket only while its slot still holds that same socket generation. Neither helper clobbers guest socket errno.
int dm_net_dup_native(int guest, uint64_t *generation) {
    net_ref r;
    if (net_borrow_raw(guest, &r, 0)) return -1;
    if (r.relay) { close(r.fd); return -1; }   // no native descriptor behind a virtual UDP socket
    if (generation) *generation = r.generation;
    return r.fd;
}
int dm_net_close_generation(int guest, uint64_t generation) {
    if (!dm_net_owns(guest)) return -1;
    int slot = guest - DM_NET_FD_BASE;
    dm_host_mutex_lock(&g_net_lock);
    if (!g_net[slot].used || g_net[slot].type == NET_EVENT || g_net[slot].generation != generation) {
        pthread_mutex_unlock(&g_net_lock);
        return -1;
    }
    relay_queue_clear_locked(&g_net[slot]);
    int fd = g_net[slot].native, peer = g_net[slot].peer; g_net[slot].used = 0;   // checked and released under one lock: a Close and reuse on another thread cannot come between
    pthread_mutex_unlock(&g_net_lock);
    if (peer >= 0) close(peer);
    shutdown(fd, SHUT_RDWR);
    return close(fd) < 0 ? -1 : 0;
}
int dm_net_bind(int guest, const void *addr, unsigned len) {
    struct sockaddr_in a; if (net_addr_in(addr, len, &a)) return -1;
    net_ref r; if (net_borrow(guest, &r)) return -1;
    if (r.relay) {
        uint32_t vip = dm_relay_vip();
        if (a.sin_addr.s_addr && a.sin_addr.s_addr != vip && !net_loopback(a.sin_addr.s_addr)) { close(r.fd); return net_error(99); }
        net_slot *s = net_lock_slot(&r);
        if (!s) { close(r.fd); return -1; }
        int err = 0;
        uint16_t port = ntohs(a.sin_port);
        if (s->bound_port) err = 22;
        if (!err && port) {
            for (int i = 0; i < NET_SLOTS; i++) {
                net_slot *o = &g_net[i];
                if (o != s && o->used && o->relay && o->bound_port == port && !(s->reuse && o->reuse) &&
                    (!o->bound_addr || !a.sin_addr.s_addr || o->bound_addr == a.sin_addr.s_addr)) { err = 98; break; }
            }
        }
        if (!err && !port && !(port = relay_alloc_port_locked())) err = 98;
        if (!err) { s->bound_addr = a.sin_addr.s_addr; s->bound_port = port; }
        pthread_mutex_unlock(&g_net_lock);
        close(r.fd);
        return err ? net_error(err) : 0;
    }
    if (dm_net_relay_enabled() && r.type == 1 && !net_loopback(a.sin_addr.s_addr)) {
        // TCP is loopback-native only in relay mode; binding the vip or
        // INADDR_ANY means loopback (name still reports the vip for a vip
        // bind). Binding ANY for real exposed the guest listener on every
        // real interface, where anyone on the Wi-Fi could connect to it.
        if (a.sin_addr.s_addr && a.sin_addr.s_addr != dm_relay_vip()) { close(r.fd); return net_error(99); }
        struct sockaddr_in any = a; any.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        int result = bind(r.fd, (struct sockaddr *)&any, sizeof any), err = errno;
        if (!result) {
            net_slot *s = net_lock_slot(&r);
            if (s) { s->bound_addr = a.sin_addr.s_addr; pthread_mutex_unlock(&g_net_lock); }
            else result = -1;
        }
        close(r.fd);
        return result < 0 && err ? net_error(net_errno(err)) : result;
    }
    if (!dm_net_lan_isolated()) {
        int result = bind(r.fd, (struct sockaddr *)&a, sizeof a), err = errno; close(r.fd);
        return net_host_result(result, err);
    }
    net_ifcache_refresh();   // unlocked, before the snapshot lookup and g_net_lock
    unsigned scope = net_local_interface(a.sin_addr.s_addr, 0);
    net_slot *s = net_lock_slot(&r);
    if (!s) { close(r.fd); return -1; }
    unsigned previous = s->scope;
    int err = a.sin_addr.s_addr && !scope ? EADDRNOTAVAIL : 0;
    if (!err && (s->connection == NET_NATIVE_PEER || s->listener)) err = EINVAL;
    if (!err) err = net_set_scope(r.fd, s, scope);
    if (!err && bind(r.fd, (struct sockaddr *)&a, sizeof a) < 0) err = errno;
    if (!err) s->bound_addr = a.sin_addr.s_addr;
    else (void)net_set_scope(r.fd, s, previous);
    pthread_mutex_unlock(&g_net_lock);
    close(r.fd);
    return err ? net_error(net_errno(err)) : 0;
}
// LAN-mode connect: index is the destination's on-link interface, or 0 for a virtual UDP broadcast peer
static int net_connect_lan_locked(int fd, net_slot *s, const struct sockaddr_in *a, unsigned index, int broadcast, unsigned local_scope) {
    if (s->listener) return EOPNOTSUPP;
    if (s->connecting) return EALREADY;
    if (!index && (!broadcast || s->type != 2)) return ENETUNREACH;
    uint32_t dest = a->sin_addr.s_addr;
    if (s->bound_addr && (!local_scope || (index && local_scope != index))) return EADDRNOTAVAIL;
    if (s->connection == NET_NATIVE_PEER) {
        if (s->type == 1) {
            struct tcp_connection_info info;
            socklen_t n = sizeof info;
            if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &n) < 0) return errno;
            enum { NET_TCPS_CLOSED = 0, NET_TCPS_SYN_SENT = 2, NET_TCPS_SYN_RECEIVED = 3 };
            if (info.tcpi_state == NET_TCPS_SYN_SENT || info.tcpi_state == NET_TCPS_SYN_RECEIVED) return EALREADY;
            if (info.tcpi_state != NET_TCPS_CLOSED) return EISCONN;
        } else {
            // AF_UNSPEC cannot disconnect IPv4 on Darwin. disconnectx keeps the port and clears the source.
            if (disconnectx(fd, SAE_ASSOCID_ANY, SAE_CONNID_ANY) < 0) return errno;
        }
        s->connection = NET_UNCONNECTED;
    }
    if (!index) {
        int err = net_set_scope(fd, s, local_scope);
        if (err) return err;
        s->connection = NET_BROADCAST_PEER;
        s->conn_addr = dest;
        s->conn_port = a->sin_port;
        return 0;
    }
    int err = net_set_scope(fd, s, index);
    if (err) return err;
    if (connect(fd, (const struct sockaddr *)a, sizeof *a) < 0) {
        err = errno;
        if (s->type != 1 || err != EINPROGRESS) {
            (void)net_set_scope(fd, s, local_scope);
            return err;
        }
    }
    s->connection = NET_NATIVE_PEER;
    s->conn_addr = dest;
    s->conn_port = a->sin_port;
    if (s->type == 2 && s->bound_addr && net_source(fd) != s->bound_addr) {
        if (!disconnectx(fd, SAE_ASSOCID_ANY, SAE_CONNID_ANY)) s->connection = NET_UNCONNECTED;
        return EADDRNOTAVAIL;
    }
    return err;
}
// Reap a LAN connect left in progress by a blocking-connect timeout (or a non-blocking
// connect): the kernel handshake continues after the timeout is reported, so the slot
// must stay NET_NATIVE_PEER/connecting until it resolves -- marking it unconnected let
// a second connect race the first handshake. Returns 0 when nothing was connecting,
// else the errno a repeated connect should report (EALREADY/EISCONN/the failure).
// Caller holds g_net_lock.
static int net_connect_reap_locked(int fd, net_slot *s) {
    if (!s->connecting) return 0;
    struct pollfd p = {.fd = fd, .events = POLLOUT};
    if (poll(&p, 1, 0) <= 0 || !(p.revents & (POLLOUT | POLLERR | POLLHUP))) return EALREADY;
    int err = 0; socklen_t n = sizeof err;
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &n) < 0) err = errno;
    if (!err) err = s->connect_error;
    s->connecting = 0;
    if (err) { s->connection = NET_UNCONNECTED; s->connect_error = err; return err; }
    return EISCONN;
}
int dm_net_connect(int guest, const void *addr, unsigned len) {
    struct sockaddr_in a; if (net_addr_in(addr, len, &a)) return -1;
    net_ref r; if (net_borrow(guest, &r)) return -1;
    if (r.relay) {
        uint32_t dst = a.sin_addr.s_addr;
        int broadcast = dst == INADDR_BROADCAST || dst == dm_relay_broadcast();
        if (!dst) { close(r.fd); return net_error(22); }
        if (!broadcast && !net_loopback(dst) && !relay_dst_host(dst)) { close(r.fd); return net_error(101); }
        net_slot *s = net_lock_slot(&r);
        if (!s) { close(r.fd); return -1; }
        int err = 0;
        if (!s->bound_port && !(s->bound_port = relay_alloc_port_locked())) err = 98;
        if (!err) {
            s->connection = broadcast ? NET_BROADCAST_PEER : NET_RELAY_PEER;
            s->conn_addr = dst; s->conn_port = a.sin_port;
        }
        pthread_mutex_unlock(&g_net_lock);
        close(r.fd);
        return err ? net_error(err) : 0;
    }
    if (dm_net_relay_enabled() && r.type == 1) {
        if (!net_loopback(a.sin_addr.s_addr)) { close(r.fd); return net_error(101); }   // no TCP over the relay
        uint64_t start = net_ms();
        int result = connect(r.fd, (struct sockaddr *)&a, sizeof a), err = errno;
        if (result < 0 && err == EINPROGRESS && !r.nonblock) {
            int w = net_wait(&r, POLLOUT, r.send_ms, start);
            if (w) result = net_error(w);
            else {
                socklen_t n = sizeof err; if (getsockopt(r.fd, SOL_SOCKET, SO_ERROR, &err, &n) < 0) err = errno;
                result = err ? net_error(net_errno(err)) : 0;
            }
        } else result = net_host_result(result, err);
        if (!result) {
            net_slot *s = net_lock_slot(&r);
            if (s) {
                s->connection = NET_NATIVE_PEER; s->conn_addr = a.sin_addr.s_addr;
                s->conn_port = a.sin_port; s->scope = net_lo0();
                pthread_mutex_unlock(&g_net_lock);
            }
        }
        close(r.fd); return result;
    }
    if (!dm_net_lan_isolated()) {
        uint64_t start = net_ms(); int result = connect(r.fd, (struct sockaddr *)&a, sizeof a), err = errno;
        if (result < 0 && err == EINPROGRESS && !r.nonblock) {   // a blocking connect: wait for the handshake, then report its own result
            int w = net_wait(&r, POLLOUT, r.send_ms, start);
            if (w) result = net_error(w);
            else {
                socklen_t n = sizeof err; if (getsockopt(r.fd, SOL_SOCKET, SO_ERROR, &err, &n) < 0) err = errno;
                result = err ? net_error(net_errno(err)) : 0;
            }
        } else result = net_host_result(result, err);
        close(r.fd); return result;
    }
    // Resolve destination and bound-interface scopes unlocked before locking g_net_lock
    net_ifcache_refresh();
    unsigned index = net_peer_interface(a.sin_addr.s_addr);
    int broadcast = !index && net_broadcast_addr(a.sin_addr.s_addr);
    net_slot *s = net_lock_slot(&r);
    if (!s) { close(r.fd); return -1; }
    uint32_t bound_addr = s->bound_addr;
    pthread_mutex_unlock(&g_net_lock);
    unsigned local_scope = net_local_interface(bound_addr, 0);
    s = net_lock_slot(&r);
    if (!s) { close(r.fd); return -1; }
    // Reap only reports for the destination the guest is retrying: a resolved
    // failure for a different destination used to consume this connect call
    // (the guest got the old error and its one retry never attempted the new
    // address). Still-connecting (EALREADY) and connected (EISCONN) reap
    // results apply to any destination -- the socket is busy/connected.
    int reap = net_connect_reap_locked(r.fd, s);
    if (reap && reap != EALREADY && reap != EISCONN &&
        (s->conn_addr != a.sin_addr.s_addr || s->conn_port != a.sin_port))
        reap = 0;   // old attempt failed and is cleared; fall through to the new connect
    if (reap) { pthread_mutex_unlock(&g_net_lock); close(r.fd); return net_error(net_errno(reap)); }
    int err = net_connect_lan_locked(r.fd, s, &a, index, broadcast, local_scope);
    int wait = err == EINPROGRESS && r.type == 1 && !r.nonblock;
    if (err == EINPROGRESS && r.type == 1) { s->connecting = 1; s->connect_error = 0; }
    pthread_mutex_unlock(&g_net_lock);
    int wait_err = 0;
    if (wait) {
        wait_err = net_wait(&r, POLLOUT, r.send_ms, net_ms());
        s = net_lock_slot(&r);
        if (s) {
            uint32_t conn_addr = s->conn_addr;
            unsigned scope = s->scope;
            if (!wait_err) {
                socklen_t n = sizeof err;
                if (getsockopt(r.fd, SOL_SOCKET, SO_ERROR, &err, &n) < 0) err = errno;
                if (!err) err = s->connect_error;
                n = sizeof a;
                if (!err && getpeername(r.fd, (struct sockaddr *)&a, &n) < 0) err = errno;
            }
            // Timeout (wait_err): the handshake is still running in the kernel, so
            // connecting/connection stay as they are for net_connect_reap_locked.
            // A definite failure (err) ends the attempt; a scope change after a
            // successful handshake keeps NET_NATIVE_PEER (the socket IS connected,
            // admission checks will refuse its traffic), never a false unconnected.
            if (!wait_err) {
                s->connecting = 0;
                if (err) s->connection = NET_UNCONNECTED;
            }
            pthread_mutex_unlock(&g_net_lock);
            if (!wait_err && !err && (!scope || net_peer_interface(conn_addr) != scope)) err = ENETUNREACH;
        } else { close(r.fd); return -1; }
    }
    close(r.fd);
    if (wait_err) return net_error(wait_err);
    return err ? net_error(net_errno(err)) : 0;
}
int dm_net_listen(int guest, int backlog) {
    net_ref r; if (net_borrow(guest, &r)) return -1;
    if (!dm_net_lan_isolated()) {
        int result = listen(r.fd, backlog), err = errno; close(r.fd); return net_host_result(result, err);
    }
    net_slot *s = net_lock_slot(&r);
    if (!s) { close(r.fd); return -1; }
    int err = s->type != 1 || s->connection != NET_UNCONNECTED ? EOPNOTSUPP : listen(r.fd, backlog) < 0 ? errno : 0;
    if (!err) s->listener = 1;
    pthread_mutex_unlock(&g_net_lock);
    close(r.fd); return err ? net_error(net_errno(err)) : 0;
}
// Admits an accepted TCP connection in LAN mode based on its peer and local endpoints (Darwin reports no arrival interface for TCP)
static unsigned net_inbound_interface(int fd, uint32_t peer) {
    net_ifcache_refresh();   // caller holds no g_net_lock; lookup only copies the snapshot
    unsigned index = net_peer_interface(peer);
    uint32_t local = index ? net_source(fd) : 0;
    return local && net_local_interface(local, 0) == index ? index : 0;
}
int dm_net_accept(int guest, void *addr, unsigned *len) {
    if (addr && !len) return net_error(14);
    net_ref r; if (net_borrow(guest, &r)) return -1;
    uint64_t start = net_ms();
    if (!dm_net_lan_isolated()) {
        int fd; struct sockaddr_in a = {0};
        for (;;) {
            socklen_t n = sizeof a; fd = accept(r.fd, (struct sockaddr *)&a, &n); int err = errno;
            if (fd >= 0) break;
            if (err != EAGAIN || r.nonblock) { net_error(net_errno(err)); break; }
            int w = net_wait(&r, POLLIN, r.recv_ms, start);
            if (w) { net_error(w); break; }
        }
        close(r.fd);
        if (fd < 0) return -1;
        int result = net_register(fd, 1, r.nonblock);
        if (result >= 0) net_addr_out(addr, len, &a);
        return result;
    }
    int result = -1, dropped = 0;
    for (;;) {
        net_slot *s = net_lock_slot(&r);
        if (!s) break;
        net_slot child = {.type = 1, .nonblock = s->nonblock, .peer = -1, .connection = NET_NATIVE_PEER,
            .dontroute = s->dontroute, .ttl = s->ttl, .broadcast = s->broadcast, .no_offload = s->no_offload};
        pthread_mutex_unlock(&g_net_lock);
        struct sockaddr_in a = {0};
        socklen_t n = sizeof a;
        int fd = accept(r.fd, (struct sockaddr *)&a, &n), err = errno;
        if (fd >= 0) {
            unsigned index = n == sizeof a && a.sin_family == AF_INET ? net_inbound_interface(fd, a.sin_addr.s_addr) : 0;
            if (!index || (!dm_net_internet_enabled() && !dm_net_relay_enabled() && setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, sizeof index) < 0)) {
                close(fd);
                // Bounded drop bursts: a flooder of ineligible connections
                // must not pin this guest thread in a tight accept loop.
                // Non-blocking/timeout callers get EAGAIN after one burst;
                // a blocking caller yields 1 ms (guest core released) per
                // burst and keeps waiting, as blocking accept must, with
                // legitimate peers still reached in queue order.
                if (++dropped >= 16) {
                    if (child.nonblock || (r.recv_ms >= 0 && net_ms() - start >= (uint64_t)r.recv_ms)) {
                        net_error(11);   // EAGAIN
                        break;
                    }
                    dm_thread_native_wait(1); poll(NULL, 0, 1); dm_thread_native_wait(0);
                    dropped = 0;
                    if (!net_live(&r)) { net_error(9); break; }
                }
                continue;
            }
            child.scope = index; child.conn_addr = a.sin_addr.s_addr; child.conn_port = a.sin_port;
            result = net_register_slot(fd, child);
            if (result >= 0) net_addr_out(addr, len, &a);
            break;
        }
        if (err != EAGAIN || child.nonblock) { net_error(net_errno(err)); break; }
        int w = net_wait(&r, POLLIN, r.recv_ms, start);
        if (w) { net_error(w); break; }
    }
    close(r.fd);
    return result;
}
int dm_net_name(int guest, void *addr, unsigned *len, int peer) {
    if (!addr || !len) return net_error(14);
    net_ref r; if (net_borrow(guest, &r)) return -1;
    if (r.relay) {
        net_slot *s = net_lock_slot(&r);
        if (!s) { close(r.fd); return -1; }
        struct sockaddr_in a = {0};
        int err = 0;
        if (peer) {
            if (s->connection == NET_UNCONNECTED) err = 107;
            else { a.sin_addr.s_addr = s->conn_addr; a.sin_port = s->conn_port; }
        } else if (s->bound_port) {
            a.sin_addr.s_addr = s->bound_addr ? s->bound_addr : dm_relay_vip();
            a.sin_port = htons(s->bound_port);
        }
        pthread_mutex_unlock(&g_net_lock);
        close(r.fd);
        if (err) return net_error(err);
        net_addr_out(addr, len, &a);
        return 0;
    }
    if (!dm_net_lan_isolated()) {
        struct sockaddr_in a = {0}; socklen_t n = sizeof a;
        int result = peer ? getpeername(r.fd, (struct sockaddr *)&a, &n) : getsockname(r.fd, (struct sockaddr *)&a, &n), err = errno; close(r.fd);
        if (result >= 0) net_addr_out(addr, len, &a);
        return net_host_result(result, err);
    }
    net_slot *s = net_lock_slot(&r);
    if (!s) { close(r.fd); return -1; }
    struct sockaddr_in a = {0};
    socklen_t n = sizeof a;
    int err = 0;
    if (peer && r.type == 2) {
        if (s->connection == NET_UNCONNECTED) err = ENOTCONN;
        else { a.sin_addr.s_addr = s->conn_addr; a.sin_port = s->conn_port; }
    } else if (peer ? getpeername(r.fd, (struct sockaddr *)&a, &n) : getsockname(r.fd, (struct sockaddr *)&a, &n)) err = errno;
    else if (!peer && s->bound_addr) a.sin_addr.s_addr = s->bound_addr;
    pthread_mutex_unlock(&g_net_lock);
    close(r.fd);
    if (err) return net_error(net_errno(err));
    net_addr_out(addr, len, &a);
    return 0;
}
int dm_net_shutdown(int guest, int how) {
    if (how < 0 || how > 2) return net_error(22);
    net_ref r; if (net_borrow(guest, &r)) return -1;
    if (r.relay) {
        net_slot *s = net_lock_slot(&r);
        if (!s) { close(r.fd); return -1; }
        if (how != 1) { s->shutdown_rd = 1; relay_queue_clear_locked(s); }
        if (how != 0) s->shutdown_wr = 1;
        pthread_mutex_unlock(&g_net_lock);
        close(r.fd); return 0;
    }
    static const int methods[] = {SHUT_RD, SHUT_WR, SHUT_RDWR};
    if (dm_net_lan_isolated()) {
        // Under g_net_lock so a read shutdown never falls between a UDP receive's peek and consume (net_udp_head)
        net_slot *s = net_lock_slot(&r);
        if (!s) { close(r.fd); return -1; }
        int result = shutdown(r.fd, methods[how]), err = errno;
        pthread_mutex_unlock(&g_net_lock);
        close(r.fd); return net_host_result(result, err);
    }
    int result = shutdown(r.fd, methods[how]), err = errno; close(r.fd); return net_host_result(result, err);
}
// Commands as in main's offline service: 1 F_GETFD, 2 F_SETFD, 3 F_GETFL, 4 F_SETFL. Only O_NONBLOCK is a status flag here; the access-mode bits a caller carries over
// from F_GETFL (NEX passes O_RDWR | O_NONBLOCK, 0x802) are accepted and ignored
int dm_net_fcntl(int guest, int cmd, int value) {
    net_ref r; if (net_borrow_any(guest, &r)) return -1;
    close(r.fd);
    if (cmd == 1) return 1;   // FD_CLOEXEC
    if (cmd == 2) return 0;
    if (cmd == 3) return r.nonblock ? NX_NONBLOCK | 2 : 2;   // O_RDWR
    if (cmd != 4) return net_error(22);
    if ((unsigned)value & ~(unsigned)(NX_NONBLOCK | 3)) return net_error(22);
    dm_host_mutex_lock(&g_net_lock);
    int live = g_net[r.slot].used && g_net[r.slot].generation == r.generation;
    if (live) g_net[r.slot].nonblock = !!(value & NX_NONBLOCK);
    pthread_mutex_unlock(&g_net_lock); return live ? 0 : net_error(9);
}
static int net_message_flags(int flags, int sending) {
    if ((unsigned)flags & ~(unsigned)(NX_MSG_OOB | NX_MSG_PEEK | NX_MSG_DONTROUTE | NX_MSG_WAITALL | NX_MSG_DONTWAIT | (sending ? NX_MSG_NOSIGNAL : 0))) return net_error(95);
    if (sending && (flags & (NX_MSG_PEEK | NX_MSG_WAITALL))) return net_error(95);
    if ((flags & NX_MSG_PEEK) && (flags & NX_MSG_WAITALL)) return net_error(95);
    int out = 0;
    if (flags & NX_MSG_OOB) out |= MSG_OOB;
    if (flags & NX_MSG_PEEK) out |= MSG_PEEK;
    // In LAN mode, DONTROUTE is implicit (IP_TTL=1 + scoped routing); Darwin's MSG_DONTROUTE bypasses IP_BOUND_IF.
    if ((flags & NX_MSG_DONTROUTE) && !dm_net_lan_isolated()) out |= MSG_DONTROUTE;
    return out;   // DONTWAIT, WAITALL and blocking are handled around the non-blocking native call; NOSIGNAL always holds (SO_NOSIGPIPE)
}

typedef union {
    struct cmsghdr align;
    unsigned char bytes[CMSG_SPACE(sizeof(struct in_pktinfo))];
} net_pktinfo;

static inline ssize_t net_recv_nowait(int fd, void *buf, size_t len, int flags) {
    // clang-tidy treats recv as blocking even with MSG_DONTWAIT.
    return recv(fd, buf, len, flags | MSG_DONTWAIT);   // NOLINT(clang-analyzer-unix.BlockInCriticalSection): MSG_DONTWAIT makes this receive nonblocking
}

// LAN-mode UDP admission: peek source + IP_PKTINFO before copying into guest memory; drop ineligible datagrams.
// Returns 0 when an eligible datagram heads the queue, -1 at read-shutdown EOF, else a Darwin errno.
static int net_udp_head(int fd, const net_slot *s, struct sockaddr_in *from) {
    for (int i = 0; i < NET_DROP_BATCH; i++) {
        char byte; struct iovec io = {&byte, 1}; net_pktinfo control;
        struct msghdr msg = {.msg_name = from, .msg_namelen = sizeof *from, .msg_iov = &io, .msg_iovlen = 1,
            .msg_control = control.bytes, .msg_controllen = sizeof control.bytes};
        ssize_t got = recvmsg(fd, &msg, MSG_PEEK | MSG_DONTWAIT);
        if (got < 0) return errno;
        if (!got && !msg.msg_namelen && !msg.msg_controllen) return -1;
        struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
        if (msg.msg_namelen == sizeof *from && from->sin_family == AF_INET && !(msg.msg_flags & MSG_CTRUNC) &&
            cmsg && cmsg->cmsg_level == IPPROTO_IP && cmsg->cmsg_type == IP_PKTINFO &&
            cmsg->cmsg_len == CMSG_LEN(sizeof(struct in_pktinfo))) {
            struct in_pktinfo info; memcpy(&info, CMSG_DATA(cmsg), sizeof info);
            uint32_t source = from->sin_addr.s_addr;
            int internet_bcast = dm_net_internet_enabled() &&
                (info.ipi_addr.s_addr == (uint32_t)INADDR_BROADCAST || net_local_interface(info.ipi_addr.s_addr, 1)) &&
                !net_manual_peer(source);
            if (!internet_bcast && info.ipi_ifindex && info.ipi_ifindex == net_peer_interface(source) &&
                (!s->bound_addr || s->bound_addr == info.ipi_addr.s_addr) &&
                (s->connection != NET_NATIVE_PEER ||
                 (info.ipi_ifindex == s->scope && source == s->conn_addr && from->sin_port == s->conn_port))) return 0;
        }
        // Hold g_net_lock so peek + drop is atomic.
        if (net_recv_nowait(fd, &byte, sizeof byte, 0) < 0) return errno;
    }
    return EAGAIN;
}
long dm_net_recv(int guest, void *buf, unsigned long len, int flags, void *addr, unsigned *addrlen) {
    if ((!buf && len) || (addr && !addrlen)) return net_error(14);
    if (len > SSIZE_MAX) return net_error(22);
    int hostflags = net_message_flags(flags, 0); if (hostflags < 0) return -1;
    net_ref r; if (net_borrow(guest, &r)) return -1;
    uint64_t start = net_ms(); long result = -1; size_t total = 0; struct sockaddr_in a = {0};
    if (r.relay) {
        dm_guest_write_prepare(buf, len);
        for (;;) {
            net_slot *s = net_lock_slot(&r);
            if (!s) { close(r.fd); return -1; }
            relay_rx *node = s->rx_head;
            if (node && !(flags & NX_MSG_PEEK)) {
                s->rx_head = node->next;
                if (!s->rx_head) s->rx_tail = NULL;
                s->rx_count--;
                // Drain the wakeup byte under the lock, atomically with the queue
                // becoming empty (see relay_deliver_guest): a packet enqueued after
                // this unlock sends a fresh byte that no drain can eat.
                if (!s->rx_count && s->native >= 0) { char b[64]; while (recv(s->native, b, sizeof b, MSG_DONTWAIT) > 0) {} }
                pthread_mutex_unlock(&g_net_lock);
                size_t got = node->len < len ? node->len : len;   // copy/free off the socket-table lock
                if (got) memcpy(buf, node->data, got);
                a.sin_addr.s_addr = node->src_n; a.sin_port = htons(node->src_port);
                free(node);
                close(r.fd);
                if (addr) net_addr_out(addr, addrlen, &a);
                return (long)got;
            }
            if (node) {   // PEEK: the node stays queued, so its copy stays under the lock
                size_t got = node->len < len ? node->len : len;
                if (got) memcpy(buf, node->data, got);
                a.sin_addr.s_addr = node->src_n; a.sin_port = htons(node->src_port);
                pthread_mutex_unlock(&g_net_lock);
                close(r.fd);
                if (addr) net_addr_out(addr, addrlen, &a);
                return (long)got;
            }
            int shut = s->shutdown_rd;
            pthread_mutex_unlock(&g_net_lock);
            if (shut) { close(r.fd); if (addr) *addrlen = 0; return 0; }
            if (r.nonblock || (flags & NX_MSG_DONTWAIT)) { close(r.fd); return net_error(11); }
            int w = net_wait(&r, POLLIN, r.recv_ms, start);
            if (w) { close(r.fd); return net_error(w); }
        }
    }
    if (!dm_net_lan_isolated()) {
        int have_addr = 0;
        for (;;) {
            dm_guest_write_prepare(buf ? (char *)buf + total : NULL, len - total);
            socklen_t n = sizeof a;
            ssize_t got = recvfrom(r.fd, buf ? (char *)buf + total : NULL, len - total, hostflags, addr ? (struct sockaddr *)&a : NULL, addr ? &n : NULL); int err = errno;
            if (got >= 0) {
                total += (size_t)got; result = (long)total;
                if (addr && r.type == 2 && n == sizeof a && a.sin_family == AF_INET) have_addr = 1;
                if (!got || r.type != 1 || !(flags & NX_MSG_WAITALL) || r.nonblock || (flags & NX_MSG_DONTWAIT) || total == len) break;
                continue;
            }
            if (err != EAGAIN || r.nonblock || (flags & NX_MSG_DONTWAIT)) { if (!total) result = net_error(net_errno(err)); break; }
            int w = net_wait(&r, POLLIN, r.recv_ms, start);
            if (w) { if (!total) result = net_error(w); break; }
        }
        close(r.fd);
        if (addr && result >= 0) {
            if (have_addr) net_addr_out(addr, addrlen, &a);
            else *addrlen = 0;
        }
        return result;
    }
    int eof = 0;
    for (;;) {
        char *out = buf ? (char *)buf + total : NULL;
        dm_guest_write_prepare(out, len - total);
        net_ifcache_refresh();   // admission lookups under g_net_lock read the snapshot, never getifaddrs
        net_slot *s = net_lock_slot(&r);
        if (!s) break;
        int err = 0;
        if (s->connection == NET_NATIVE_PEER && !net_native_onlink(s)) err = ENETUNREACH;
        if (!err && r.type == 2) err = net_udp_head(r.fd, s, &a);
        eof = err < 0;
        ssize_t got = eof ? 0 : -1;
        if (!err) {
            got = net_recv_nowait(r.fd, out, len - total, hostflags);
            if (got < 0) err = errno;
        }
        pthread_mutex_unlock(&g_net_lock);
        if (got >= 0) {
            total += (size_t)got; result = (long)total;
            if (!got || r.type != 1 || !(flags & NX_MSG_WAITALL) || r.nonblock || (flags & NX_MSG_DONTWAIT) || total == len) break;
            continue;
        }
        if (err != EAGAIN || r.nonblock || (flags & NX_MSG_DONTWAIT)) { if (!total) result = net_error(net_errno(err)); break; }
        int w = net_wait(&r, POLLIN, r.recv_ms, start);
        if (w) { if (!total) result = net_error(w); break; }
    }
    close(r.fd);
    if (addr && result >= 0) {
        if (r.type == 2 && !eof) net_addr_out(addr, addrlen, &a);
        else *addrlen = 0;
    }
    return result;
}
static ssize_t net_udp_output(int fd, const net_slot *s, const void *buf, size_t len, int flags,
                              const struct sockaddr_in *a, unsigned index) {
    if (s->bound_addr && index != s->scope) {
        errno = EADDRNOTAVAIL;
        return -1;
    }
    struct iovec io = {(void *)buf, len}; net_pktinfo control = {0};
    struct msghdr msg = {.msg_name = (void *)a, .msg_namelen = sizeof *a, .msg_iov = &io, .msg_iovlen = 1,
        .msg_control = control.bytes, .msg_controllen = sizeof control.bytes};
    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
    cmsg->cmsg_len = CMSG_LEN(sizeof(struct in_pktinfo));
    cmsg->cmsg_level = IPPROTO_IP; cmsg->cmsg_type = IP_PKTINFO;
    struct in_pktinfo info = {.ipi_ifindex = s->bound_addr ? 0 : index, .ipi_spec_dst.s_addr = s->bound_addr};
    memcpy(CMSG_DATA(cmsg), &info, sizeof info);
    return sendmsg(fd, &msg, flags);
}
static int net_bcast_tolerable(int e) {
    return e == EACCES || e == EPERM || e == EHOSTUNREACH || e == ENETUNREACH || e == EADDRNOTAVAIL || e == ENETDOWN || e == EHOSTDOWN || e == ENOPROTOOPT;
}
// Additive LAN broadcast: first sends a real 1-hop IPv4 broadcast on the LAN interface (preserving Mac–Switch LAN play),
// then fans out unicast copies to discovered/manual peers (enabling unentitled iOS / LiveContainer, where real broadcast returns EACCES/EPERM).
// slot/generation identify the guest slot when the fanout runs unlocked on a
// snapshot (dm_net_send): -1/0 when the caller holds g_net_lock. Unlocked, the
// snapshot can go stale mid-fanout (Close/reuse, broadcast/scope change), so
// liveness is rechecked before each send instead of trusting the snapshot.
static int net_fanout_live(int slot, uint64_t generation, const net_slot *snap) {
    if (slot < 0) return 1;
    dm_host_mutex_lock(&g_net_lock);
    const net_slot *cur = &g_net[slot];
    int live = cur->used && cur->generation == generation && cur->broadcast &&
               cur->bound_addr == snap->bound_addr && cur->scope == snap->scope &&
               cur->connection == snap->connection &&
               cur->conn_addr == snap->conn_addr && cur->conn_port == snap->conn_port;
    pthread_mutex_unlock(&g_net_lock);
    return live;
}
static ssize_t net_fanout(int fd, const net_slot *s, const void *buf, size_t len, int flags, uint32_t bcast_addr, uint16_t port,
                          unsigned bcast_if, const uint32_t *peers, size_t n, int slot, uint64_t generation) {
    if (!s->broadcast) { errno = EACCES; return -1; }
    if (!net_fanout_live(slot, generation, s)) { errno = EBADF; return -1; }
    int sent = 0, err = 0;
    unsigned real_if = s->bound_addr ? s->scope : bcast_if;
    // Internet mode reaches typed peers by unicast fanout only: a real broadcast would leak
    // the game's traffic onto whatever LAN the phone happens to be on.
    if (!dm_net_internet_enabled() && real_if && !net_loopback(s->bound_addr) && (bcast_addr == INADDR_BROADCAST || !s->bound_addr || bcast_if == s->scope)) {
        struct sockaddr_in ba = {.sin_len = sizeof ba, .sin_family = AF_INET, .sin_port = port, .sin_addr.s_addr = bcast_addr};
        if (net_udp_output(fd, s, buf, len, flags, &ba, real_if) >= 0) sent = 1;
        else if (!net_bcast_tolerable(errno)) err = errno;
    }
    for (size_t i = 0; i < n; i++) {
        if (!net_fanout_live(slot, generation, s)) { if (!sent) err = EBADF; break; }   // closed/reused mid-fanout: stop, do not send on a stale snapshot
        unsigned index = net_peer_interface(peers[i]);
        if (!index || (s->bound_addr && index != s->scope)) continue;
        struct sockaddr_in pa = {.sin_len = sizeof pa, .sin_family = AF_INET, .sin_port = port, .sin_addr.s_addr = peers[i]};
        if (net_udp_output(fd, s, buf, len, flags, &pa, index) >= 0) sent = 1;
        else err = errno;
    }
    if (sent || !err) return (ssize_t)len;
    errno = err;
    return -1;
}
static ssize_t net_send_lan_locked(int fd, const net_slot *s, const void *buf, size_t len, int flags, const struct sockaddr_in *a,
                                   unsigned index, int broadcast, unsigned bcast_if, const uint32_t *peers, size_t npeers) {
    if (s->connection == NET_NATIVE_PEER) {
        if (a) { errno = EISCONN; return -1; }
        if (!net_native_onlink(s)) { errno = ENETUNREACH; return -1; }
        return send(fd, buf, len, flags);
    }
    if (s->type == 1) {
        if (a) { errno = ENOTCONN; return -1; }
        return send(fd, buf, len, flags);
    }
    if (!a) {
        if (s->connection == NET_BROADCAST_PEER) return net_fanout(fd, s, buf, len, flags, s->conn_addr, s->conn_port, bcast_if, peers, npeers, -1, 0);   // g_net_lock held by caller
        errno = EDESTADDRREQ;
        return -1;
    }
    if (index) return net_udp_output(fd, s, buf, len, flags, a, index);
    if (broadcast) return net_fanout(fd, s, buf, len, flags, a->sin_addr.s_addr, a->sin_port, bcast_if, peers, npeers, -1, 0);
    errno = ENETUNREACH;
    return -1;
}
static unsigned net_broadcast_interface(uint32_t bcast_addr) {
    if (bcast_addr != INADDR_BROADCAST) return net_local_interface(bcast_addr, 1);
    uint32_t lan_ip = 0;
    return !dm_net_ipconfig(&lan_ip, NULL) ? net_local_interface(lan_ip, 0) : 0;
}
long dm_net_send(int guest, const void *buf, unsigned long len, int flags, const void *addr, unsigned addrlen) {
    if (!buf && len) return net_error(14);
    if (len > SSIZE_MAX) return net_error(22);
    struct sockaddr_in a; if (addr && net_addr_in(addr, addrlen, &a)) return -1;
    int hostflags = net_message_flags(flags, 1); if (hostflags < 0) return -1;
    net_ref r; if (net_borrow(guest, &r)) return -1;
    if (r.type == 2 && len > NET_UDP_MAX) { close(r.fd); return net_error(90); }   // EMSGSIZE
    if (r.relay) {
        net_slot *s = net_lock_slot(&r);
        if (!s) { close(r.fd); return -1; }
        uint32_t dst = addr ? a.sin_addr.s_addr : s->conn_addr;
        uint16_t dst_port = addr ? ntohs(a.sin_port) : ntohs(s->conn_port);
        int err = 0;
        if (s->shutdown_wr) err = 108;
        else if (!addr && s->connection == NET_UNCONNECTED) err = 89;
        else if (!dst) err = 22;
        int broadcast = dst == INADDR_BROADCAST || dst == dm_relay_broadcast();
        if (!err && broadcast && !s->broadcast) err = 13;
        if (!err && !broadcast && !net_loopback(dst) && !relay_dst_host(dst)) err = 101;
        if (!err && !s->bound_port && !(s->bound_port = relay_alloc_port_locked())) err = 98;
        uint16_t src_port = s->bound_port;
        pthread_mutex_unlock(&g_net_lock);
        close(r.fd);
        if (err) return net_error(err);
        if (dst == dm_relay_vip() || net_loopback(dst)) {   // the relay does not loop our own packets back
            relay_deliver_guest(net_loopback(dst) ? htonl(INADDR_LOOPBACK) : dst, src_port, dst, dst_port, buf, len);
            return (long)len;
        }
        int src_rc = dm_relay_send_udp(dst, dst_port, src_port, buf, len);
        if (src_rc) return net_error(src_rc == -2 ? 90 : 101);   // EMSGSIZE past the 1472 one-datagram cap
        return (long)len;
    }
    uint64_t start = net_ms();
    if (!dm_net_lan_isolated()) {
        long result;
        for (;;) {
            result = addr ? sendto(r.fd, buf, len, hostflags, (struct sockaddr *)&a, sizeof a) : send(r.fd, buf, len, hostflags); int err = errno;
            if (result >= 0) break;
            if (err != EAGAIN || r.nonblock || (flags & NX_MSG_DONTWAIT)) { result = net_error(net_errno(err)); break; }
            int w = net_wait(&r, POLLOUT, r.send_ms, start);
            if (w) { result = net_error(w); break; }
        }
        close(r.fd); return result;
    }
    // Resolve interface scope, broadcast interface, and peer roster unlocked before locking g_net_lock
    net_ifcache_refresh();
    unsigned index = addr ? net_peer_interface(a.sin_addr.s_addr) : 0;
    int broadcast = addr && !index && net_broadcast_addr(a.sin_addr.s_addr);
    unsigned bcast_if = broadcast ? net_broadcast_interface(a.sin_addr.s_addr) : 0;
    int want = broadcast, fetched = 0;
    uint32_t peers[DM_NET_LAN_PEER_CAP];
    size_t npeers = 0;
    long result = -1;
    for (;;) {
        if (want) { npeers = net_fanout_peers(peers, DM_NET_LAN_PEER_CAP); fetched = 1; }   // refetch per attempt: an EAGAIN retry must not fan out to the first attempt's stale roster
        net_ifcache_refresh();   // as in dm_net_recv: no getifaddrs under g_net_lock
        net_slot *s = net_lock_slot(&r);
        if (!s) break;
        if (!addr && s->connection == NET_BROADCAST_PEER && !fetched) {
            uint32_t conn_bcast = s->conn_addr;
            pthread_mutex_unlock(&g_net_lock);
            bcast_if = net_broadcast_interface(conn_bcast);
            want = 1;
            continue;
        }
        int err;
        if (s->type == 2 && s->connection != NET_NATIVE_PEER &&
            ((addr && broadcast) || (!addr && s->connection == NET_BROADCAST_PEER))) {
            // Broadcast fanout: snapshot the slot (peers were already
            // snapshotted unlocked above) and send WITHOUT g_net_lock, so
            // per-peer sends and interface lookups cannot stall every other
            // guest socket call. r.fd is a borrowed duplicate, so a
            // concurrent Close cannot reuse the descriptor under the sends;
            // its shutdown still reaches the socket and fails them.
            net_slot snap = *s;
            uint32_t baddr = addr ? a.sin_addr.s_addr : snap.conn_addr;
            uint16_t bport = addr ? a.sin_port : snap.conn_port;
            pthread_mutex_unlock(&g_net_lock);
            result = net_fanout(r.fd, &snap, buf, len, hostflags, baddr, bport, bcast_if, peers, npeers, r.slot, r.generation);
            err = errno;
        } else {
            result = net_send_lan_locked(r.fd, s, buf, len, hostflags, addr ? &a : NULL, index, broadcast, bcast_if, peers, npeers);
            err = errno;
            pthread_mutex_unlock(&g_net_lock);
        }
        if (result >= 0) break;
        if (err != EAGAIN || r.nonblock || (flags & NX_MSG_DONTWAIT)) { result = net_error(net_errno(err)); break; }
        int w = net_wait(&r, POLLOUT, r.send_ms, start);
        if (w) { result = net_error(w); break; }
    }
    close(r.fd); return result;
}

// Horizon's (FreeBSD's) level and option numbers to Darwin's. Unlisted options fail with ENOPROTOOPT rather than reach Darwin under a number that means something else there
static int net_option(int level, int option, int *hostlevel, int *hostoption, unsigned *size) {
    *size = sizeof(int);
    if (level == 0xffff) {
        *hostlevel = SOL_SOCKET;
        switch (option) {
            case 1: *hostoption = SO_DEBUG; break; case 2: *hostoption = SO_ACCEPTCONN; break;
            case 4: *hostoption = SO_REUSEADDR; break; case 8: *hostoption = SO_KEEPALIVE; break;
            case 16: *hostoption = SO_DONTROUTE; break; case 32: *hostoption = SO_BROADCAST; break;
            case 128: *hostoption = SO_LINGER; *size = sizeof(struct linger); break;
            case 256: *hostoption = SO_OOBINLINE; break; case 512: *hostoption = SO_REUSEPORT; break;
            case 0x800: *hostoption = SO_NOSIGPIPE; break;
            case 0x1001: *hostoption = SO_SNDBUF; break; case 0x1002: *hostoption = SO_RCVBUF; break;
            case 0x1003: *hostoption = SO_SNDLOWAT; break; case 0x1004: *hostoption = SO_RCVLOWAT; break;
            case 0x1007: *hostoption = SO_ERROR; break; case 0x1008: *hostoption = SO_TYPE; break;
            default: return net_error(92);
        }
    } else if (level == 6) {
        *hostlevel = IPPROTO_TCP;
        if (option == 1) *hostoption = TCP_NODELAY;
        else if (option == 2) *hostoption = TCP_MAXSEG;
        else return net_error(92);
    } else if (level == 0) {
        *hostlevel = IPPROTO_IP;
        switch (option) {
            case 3: *hostoption = IP_TOS; break; case 4: *hostoption = IP_TTL; break;
            case 9: *hostoption = IP_MULTICAST_IF; *size = 4; break;
            case 10: *hostoption = IP_MULTICAST_TTL; *size = 1; break;
            case 11: *hostoption = IP_MULTICAST_LOOP; *size = 1; break;
            case 12: *hostoption = IP_ADD_MEMBERSHIP; *size = 8; break;
            case 13: *hostoption = IP_DROP_MEMBERSHIP; *size = 8; break;
            default: return net_error(92);
        }
    } else return net_error(92);
    return 0;
}
int dm_net_sockopt(int guest, int level, int option, void *value, unsigned *len, int set) {
    if (!value || !len) return net_error(14);
    net_ref r; if (net_borrow(guest, &r)) return -1;
    if (level == 0xffff && (option == 0x1005 || option == 0x1006)) {
        // SO_SNDTIMEO / SO_RCVTIMEO bound this transport's own waits (the native socket never blocks). Horizon's service takes a u32 of milliseconds; the SDK also passes
        // its 16-byte TimeVal. Zero means no timeout
        int64_t ms;
        if (set) {
            if (*len == 4) { uint32_t v; memcpy(&v, value, 4); ms = v ? (int64_t)v : -1; }
            else if (*len == sizeof(nx_timeval)) {
                nx_timeval v; memcpy(&v, value, sizeof v);
                if (v.sec < 0 || v.usec < 0 || v.usec >= 1000000 || v.sec > INT_MAX / 1000) { close(r.fd); return net_error(22); }
                ms = v.sec * 1000 + (v.usec + 999) / 1000; if (!ms) ms = -1;
            } else { close(r.fd); return net_error(22); }
            dm_host_mutex_lock(&g_net_lock);
            int live = g_net[r.slot].used && g_net[r.slot].generation == r.generation;
            if (live) { if (option == 0x1005) g_net[r.slot].send_ms = ms; else g_net[r.slot].recv_ms = ms; }
            pthread_mutex_unlock(&g_net_lock); close(r.fd); return live ? 0 : net_error(9);
        }
        ms = option == 0x1005 ? r.send_ms : r.recv_ms; if (ms < 0) ms = 0;
        if (*len >= sizeof(nx_timeval)) { nx_timeval v = {ms / 1000, ms % 1000 * 1000}; memcpy(value, &v, sizeof v); *len = sizeof v; }
        else if (*len >= 4) { uint32_t v = (uint32_t)ms; memcpy(value, &v, 4); *len = 4; }
        else { close(r.fd); return net_error(22); }
        close(r.fd); return 0;
    }
    if (level == 0xffff && (option == 0x4000 || option == 0x8000)) {
        // SO_NO_OFFLOAD / SO_NO_DDP: Horizon's sockets are FreeBSD's, where any socket takes these so_options bits. macOS has neither, so the slot keeps them
        // (hle_net.c dm_sk_setopt has the offline side and the game that sets one)
        if (*len < 4 || (set && *len != 4)) { close(r.fd); return net_error(22); }
        int v = 0; if (set) memcpy(&v, value, 4); else dm_guest_write_prepare(value, 4);
        dm_host_mutex_lock(&g_net_lock);
        int live = g_net[r.slot].used && g_net[r.slot].generation == r.generation;
        if (live && set) { g_net[r.slot].no_offload &= ~option; if (v) g_net[r.slot].no_offload |= option; }
        else if (live) v = g_net[r.slot].no_offload & option;
        pthread_mutex_unlock(&g_net_lock);
        if (live && !set) { memcpy(value, &v, 4); *len = 4; }
        close(r.fd); return live ? 0 : net_error(9);
    }
    if (r.relay) {   // virtual socket: shadow the options guests read back, refuse the rest like LAN mode
        if (level == 0xffff && option == 128) {   // SO_LINGER: shadowed, so a get never leaves the guest's struct uninitialized
            if (*len < 8 || (set && *len != 8)) { close(r.fd); return net_error(22); }
            if (!set) dm_guest_write_prepare(value, 8);
            net_slot *ls = net_lock_slot(&r);
            if (!ls) { close(r.fd); return -1; }
            if (set) {
                int v[2]; memcpy(v, value, sizeof v);
                ls->linger_on = !!v[0]; ls->linger_secs = v[1];
            } else {
                int v[2] = {ls->linger_on, ls->linger_secs};
                memcpy(value, v, sizeof v);
                *len = sizeof v;
            }
            pthread_mutex_unlock(&g_net_lock);
            close(r.fd); return 0;
        }
        if (*len < 4 || (set && *len != 4)) { close(r.fd); return net_error(22); }
        int v = 0;
        if (set) memcpy(&v, value, 4); else dm_guest_write_prepare(value, 4);
        net_slot *s = net_lock_slot(&r);
        if (!s) { close(r.fd); return -1; }
        int err = 0;
        if (level == 0xffff && option == 32) { if (set) s->broadcast = !!v; else v = s->broadcast; }
        else if (level == 0xffff && option == 0x1008) { if (set) err = 92; else v = 2; }
        else if (level == 0xffff && option == 0x1007) { if (set) err = 92; else v = 0; }
        else if (level == 0xffff && (option == 0x1001 || option == 0x1002)) { if (!set) v = 262144; }
        else if (level == 0xffff && (option == 4 || option == 512)) { if (set) s->reuse = !!v; else v = s->reuse; }
        else if (level == 0xffff && (option == 8 || option == 16 ||
                                     option == 256 || option == 0x800 || option == 1)) { if (!set) v = option == 0x800; }
        else if (level == 0 && option == 4) { if (set) { if ((unsigned)v > 255) err = 22; else s->ttl = v; } else v = s->ttl; }
        else if (level == 0 && option == 3) { if (!set) v = 0; }
        else err = 92;
        pthread_mutex_unlock(&g_net_lock);
        close(r.fd);
        if (err) return net_error(err);
        if (!set) { memcpy(value, &v, 4); *len = 4; }
        return 0;
    }
    int hl, ho; unsigned size;
    if (net_option(level, option, &hl, &ho, &size)) { close(r.fd); return -1; }
    if (set && level == 0xffff && (option == 2 || option == 0x1007 || option == 0x1008)) { close(r.fd); return net_error(92); }   // read-only
    if (*len < size || (set && *len != size)) { close(r.fd); return net_error(22); }
    int lan = dm_net_lan_isolated();
    if (lan && set && level == 0 && (option == 12 || option == 13)) {
        close(r.fd); return net_error(92);   // IGMP membership can emit traffic through interfaces outside LAN isolation
    }
    // Prepare guest output span before taking g_net_lock (and before getsockopt's kernel copyout)
    if (!set) dm_guest_write_prepare(value, size);
    net_slot *s = net_lock_slot(&r);
    if (!s) { close(r.fd); return -1; }
    socklen_t n = size;
    int result = 0, err = 0;
    int *shadow = NULL;
    if (lan) {
        // In LAN mode keep IP_TTL=1 and IP_BOUND_IF routing intact in the kernel while letting the guest read back its requested value
        if (hl == SOL_SOCKET && ho == SO_DONTROUTE) shadow = &s->dontroute;
        else if (hl == IPPROTO_IP && ho == IP_TTL) shadow = &s->ttl;
    }
    if (shadow) {
        if (set) {
            int v; memcpy(&v, value, sizeof v);
            if (ho == IP_TTL && (unsigned)v > UINT8_MAX) { result = -1; err = EINVAL; }
            else *shadow = ho == IP_TTL ? v : !!v;
        } else {
            memcpy(value, shadow, sizeof *shadow);
            *len = sizeof *shadow;
        }
    } else if (lan && !set && hl == SOL_SOCKET && ho == SO_BROADCAST) {
        memcpy(value, &s->broadcast, sizeof s->broadcast);
        *len = sizeof s->broadcast;
    } else {
        // Always keep SO_NOSIGPIPE on in the kernel: a guest that clears it gets EPIPE as Horizon gives, not a process-ending SIGPIPE.
        // SO_BROADCAST is applied to the real socket too (so macOS can transmit real IPv4 broadcasts), tolerating refusal on unentitled iOS in LAN mode.
        int one = 1; void *hostvalue = level == 0xffff && option == 0x800 ? &one : value;
        result = set ? setsockopt(r.fd, hl, ho, hostvalue, n) : getsockopt(r.fd, hl, ho, value, &n);
        err = errno;
        if (set && hl == SOL_SOCKET && ho == SO_BROADCAST) {
            if (result >= 0 || (lan && net_bcast_tolerable(err))) {
                int v; memcpy(&v, value, sizeof v);
                s->broadcast = !!v; result = 0; err = 0;
            }
        }
        if (!set && result >= 0) {
            *len = n;
            if (level == 0xffff && option == 0x1007 && n == 4) {
                int e; memcpy(&e, value, 4);
                if (s->connecting && e) { s->connect_error = e; s->connecting = 0; s->connection = NET_UNCONNECTED; }
                else if (s->connecting) (void)net_connect_reap_locked(r.fd, s);   // writable with no error: handshake done
                e = net_errno(e); memcpy(value, &e, 4);   // SO_ERROR is an errno too
            }
            if (level == 0xffff && option == 0x1008 && n == 4) { int t; memcpy(&t, value, 4); t = t == SOCK_STREAM ? 1 : t == SOCK_DGRAM ? 2 : t; memcpy(value, &t, 4); }
        }
    }
    pthread_mutex_unlock(&g_net_lock);
    close(r.fd); return net_host_result(result, err);
}

// Horizon's poll bits: POLLIN 1, PRI 2, OUT 4, ERR 8, HUP 0x10, NVAL 0x20, RDNORM 0x40, RDBAND 0x80, WRBAND 0x100 (WRNORM = OUT)
static short net_poll_events(uint16_t e) {
    short h = 0;
    if (e & 1) h |= POLLIN; if (e & 2) h |= POLLPRI; if (e & 4) h |= POLLOUT;
    if (e & 0x40) h |= POLLRDNORM; if (e & 0x80) h |= POLLRDBAND; if (e & 0x100) h |= POLLWRBAND;
    return h;
}
static int16_t net_poll_revents(short h) {
    int16_t e = 0;
    if (h & POLLIN) e |= 1; if (h & POLLPRI) e |= 2; if (h & POLLOUT) e |= 4;
    if (h & POLLERR) e |= 8; if (h & POLLHUP) e |= 0x10; if (h & POLLNVAL) e |= 0x20;
    if (h & POLLRDNORM) e |= 0x40; if (h & POLLRDBAND) e |= 0x80; if (h & POLLWRBAND) e |= 0x100;
    return e;
}
// Urgent data (guest POLLPRI / POLLRDBAND) is not asked of Darwin's poll: Darwin poll never reports TCP urgent data and reports both bits at every EOF (TCP and UDP alike).
// A stream asking for them is watched on a kqueue instead (EVFILT_EXCEPT with NOTE_OOB), whose fd is the host poll's last entry so an arrival ends the wait.
int dm_net_poll(void *fds, uint64_t count, int timeout_ms) {
    if (count > DM_NET_FD_END) return net_error(22);
    if (count && !fds) return net_error(14);
    nx_pollfd *guest = fds; size_t cap = (size_t)count + 1;
    struct pollfd *host = calloc(cap, sizeof *host); net_ref *refs = calloc(cap, sizeof *refs); short *urgent = calloc(cap, sizeof *urgent);
    if (!host || !refs || !urgent) { free(host); free(refs); free(urgent); return net_error(12); }
    for (size_t i = 0; i < cap; i++) refs[i].fd = host[i].fd = -1;
    int result = 0, invalid = 0, kq = -1;
    for (uint64_t i = 0; i < count; i++) {
        // The game's own array: snapshot fd and events once, so a concurrent edit cannot change which descriptor a borrowed duplicate stands for
        int fd = guest[i].fd; uint16_t events = (uint16_t)guest[i].events;
        if (!dm_net_owns(fd)) continue;
        guest[i].revents = 0;
        if (net_borrow_raw(fd, &refs[i], 1)) { refs[i].fd = -1; guest[i].revents = 0x20; invalid++; continue; }   // POLLNVAL (never clobbers errno)
        short asked = net_poll_events(events);
        host[i].fd = refs[i].fd; host[i].events = asked & ~(POLLPRI | POLLRDBAND);
        if (refs[i].type != 1 || !(asked & (POLLPRI | POLLRDBAND))) continue;
        urgent[i] = asked & (POLLPRI | POLLRDBAND);
        if (kq < 0 && (kq = host[count].fd = kqueue()) < 0) { result = net_error(net_errno(errno)); goto out; }
        struct kevent watch; EV_SET(&watch, refs[i].fd, EVFILT_EXCEPT, EV_ADD | EV_CLEAR, NOTE_OOB, 0, (void *)(uintptr_t)i);
        if (kevent(kq, &watch, 1, NULL, 0, NULL) < 0) { result = net_error(net_errno(errno)); goto out; }
        host[count].events = POLLIN;
    }
    nfds_t nfds = kq >= 0 ? (nfds_t)cap : (nfds_t)count;
    uint64_t start = net_ms();
    for (;;) {
        int wait = invalid ? 0 : NET_SLICE_MS;
        if (timeout_ms >= 0) { uint64_t elapsed = net_ms() - start, left = elapsed < (uint64_t)timeout_ms ? (uint64_t)timeout_ms - elapsed : 0; if ((uint64_t)wait > left) wait = (int)left; }
        dm_thread_native_wait(1); int ready = poll(host, nfds, wait), err = errno; dm_thread_native_wait(0);
        if (ready < 0 && err == EINTR) continue;
        if (ready < 0) { result = net_error(net_errno(err)); break; }
        if (kq >= 0 && host[count].revents) {
            struct kevent got[16]; const struct timespec now = {0, 0}; int n;
            while ((n = kevent(kq, NULL, 0, got, 16, &now)) > 0)
                for (int k = 0; k < n; k++) {
                    if (got[k].flags & (EV_EOF | EV_ERROR)) continue;
                    if (got[k].fflags & NOTE_OOB) {
                        uintptr_t idx = (uintptr_t)got[k].udata;
                        if (idx < count) host[idx].revents |= urgent[idx];
                    }
                }
        }
        result = invalid;
        for (uint64_t i = 0; i < count; i++) if (refs[i].fd >= 0) {
            int16_t revents = net_live(&refs[i]) ? net_poll_revents(host[i].revents) : 0x20;   // closed during the wait
            guest[i].revents = revents; if (revents) result++;
        }
        if (result || timeout_ms == 0 || (timeout_ms > 0 && net_ms() - start >= (uint64_t)timeout_ms)) break;
    }
out:
    for (uint64_t i = 0; i < count; i++) if (refs[i].fd >= 0) close(refs[i].fd);
    if (kq >= 0) close(kq);
    free(host); free(refs); free(urgent); return result;
}

// An event descriptor in network mode (nn::socket::EventFd; gRPC wakes its pollers with one while they poll its sockets, nn::npln). It takes a slot of the socket table, so sockets
// and event descriptors share one numbering and one host poll, and Poll, Select, Fcntl, Close and the generation checks treat it as any descriptor. Its host descriptor is the read
// end of a local socket pair that holds one byte while the counter is above zero, so a poll sees it readable exactly then; it is always writable. The flags are Horizon's: bit 0
// reads one at a time (a semaphore), bits 1 and 2 never block. The counter's lock is the table's; errors are reported through net_error only after unlocking g_net_lock.
static net_slot *net_event(int guest, uint64_t generation, int *err) {   // with g_net_lock held
    if (!dm_net_owns(guest)) { *err = 9; return NULL; }
    net_slot *e = &g_net[guest - DM_NET_FD_BASE];
    if (!e->used || (generation && e->generation != generation)) { *err = 9; return NULL; }
    if (e->type != NET_EVENT) { *err = 22; return NULL; }
    return e;
}
int dm_net_is_event(int guest) {
    if (!dm_net_owns(guest)) return 0;
    dm_host_mutex_lock(&g_net_lock);
    const net_slot *e = &g_net[guest - DM_NET_FD_BASE]; int event = e->used && e->type == NET_EVENT;
    pthread_mutex_unlock(&g_net_lock); return event;
}
int dm_net_eventfd(uint64_t initial, int flags) {
    int pair[2], one = 1;
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) < 0) return net_error(net_errno(errno));
    if (fcntl(pair[1], F_SETFL, O_NONBLOCK) < 0 || fcntl(pair[1], F_SETFD, FD_CLOEXEC) < 0 || setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) < 0) {
        int e = errno; close(pair[0]); close(pair[1]); return net_error(net_errno(e));
    }
    if (initial) (void)send(pair[1], "", 1, MSG_DONTWAIT);   // signal before publishing the slot so no concurrent reader/closer sees half-initialized state
    int guest = net_register_slot(pair[0], (net_slot){.type = NET_EVENT, .nonblock = !!(flags & 6), .peer = pair[1], .count = initial, .efd_flags = flags});
    if (guest < 0) { close(pair[1]); return -1; }
    return guest;
}
int dm_net_eventfd_read(int guest, uint64_t *value) {
    uint64_t generation = 0;
    for (;;) {
        int err = 0;
        dm_host_mutex_lock(&g_net_lock);
        net_slot *e = net_event(guest, generation, &err); if (!e) { pthread_mutex_unlock(&g_net_lock); return net_error(err); }
        generation = e->generation;
        if (e->count) {
            uint64_t take = e->efd_flags & 1 ? 1 : e->count; e->count -= take;
            // Drain under the lock so it cannot consume a subsequent writer's wakeup byte.
            if (!e->count) { char bytes[16]; while (net_recv_nowait(e->native, bytes, sizeof bytes, 0) > 0) {} }
            pthread_mutex_unlock(&g_net_lock);
            if (value) *value = take;
            return 0;
        }
        int nonblock = e->nonblock; pthread_mutex_unlock(&g_net_lock);
        if (nonblock) return net_error(11);
        net_ref r; if (net_borrow_any(guest, &r)) return -1;
        if (r.generation != generation) { close(r.fd); return net_error(9); }
        int w = net_wait(&r, POLLIN, -1, net_ms()); close(r.fd);
        if (w) return net_error(w);   // closed while waiting: EBADF
    }
}
int dm_net_eventfd_write(int guest, uint64_t value) {
    if (value == UINT64_MAX) return net_error(22);
    uint64_t generation = 0;
    for (;;) {
        int err = 0;
        dm_host_mutex_lock(&g_net_lock);
        net_slot *e = net_event(guest, generation, &err); if (!e) { pthread_mutex_unlock(&g_net_lock); return net_error(err); }
        generation = e->generation;
        if (value <= UINT64_MAX - 1 - e->count) {   // the counter's largest value is UINT64_MAX - 1
            if (!e->count && value) (void)send(e->peer, "", 1, MSG_DONTWAIT);
            e->count += value; pthread_mutex_unlock(&g_net_lock); return 0;
        }
        int nonblock = e->nonblock; pthread_mutex_unlock(&g_net_lock);
        if (nonblock) return net_error(11);
        dm_thread_native_wait(1); (void)poll(NULL, 0, NET_SLICE_MS); dm_thread_native_wait(0);   // a full counter waits for a read
    }
}

// Read again at most once a second: games ask nifm in loops (Hades queries about once a millisecond), and getifaddrs walks every interface
static pthread_mutex_t g_ip_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_ip_at; static int g_ip_found = -1; static uint32_t g_ip_address, g_ip_mask;
// The address the system sends from to the internet: a UDP socket connected to an address past the local networks (192.0.2.1, a documentation address, so the default route
// takes it; connect sends nothing) has the route's source as its own address. 0 when there is no IPv4 route
static uint32_t net_route_source(void) {
    int s = socket(AF_INET, SOCK_DGRAM, 0); if (s < 0) return 0;
    struct sockaddr_in to = {.sin_len = sizeof to, .sin_family = AF_INET, .sin_port = htons(9)}, me = {0}; socklen_t n = sizeof me; uint32_t a = 0;
    to.sin_addr.s_addr = htonl(0xc0000201);
    if (!connect(s, (struct sockaddr *)&to, sizeof to) && !getsockname(s, (struct sockaddr *)&me, &n) && me.sin_family == AF_INET) a = me.sin_addr.s_addr;
    close(s); return a;
}
// Of the eligible interfaces, the one the default route leaves by. getifaddrs' order is not the route's: with Wi-Fi and Ethernet both up, or an iPhone's hotspot bridge beside
// its Wi-Fi, the first listed can be the other one, and a game offers the address nifm gives to other players for a direct link (Pia). The first eligible one when none
// carries the route (no route, or it leaves by an interface that is not eligible, such as a VPN tunnel)
static int net_ip_scan(uint32_t *address, uint32_t *mask) {
    net_ifcache_refresh();
    net_if_ent ifs[NET_IFCACHE_MAX];
    int nifs = net_if_snapshot(ifs);
    if (!nifs) return -1;
    uint32_t source = net_route_source(); int found = -1;
    for (int pass = source ? 0 : 1; pass < 2 && found; pass++) for (int i = 0; i < nifs; i++) {
        if (!net_lan_address(&ifs[i])) continue;
        if (!pass && ifs[i].ip != source) continue;
        *address = ifs[i].ip;
        *mask = ifs[i].mask;
        found = 0; break;
    }
    return found;
}
int dm_net_ipconfig(uint32_t *address, uint32_t *mask) {
    if (address) *address = 0;
    if (mask) *mask = 0;
    if (!dm_net_enabled()) return -1;
    if (dm_net_relay_enabled()) {
        (void)dm_relay_start();   // synchronous resolve/connect; vip is known even if the relay is down
        uint32_t vip = dm_relay_vip();
        if (!vip) return -1;
        if (address) *address = vip;
        if (mask) *mask = dm_relay_mask();
        return 0;
    }
    if (dm_net_internet_enabled()) {
        // Advertise the address peers can reach: the route source toward the first typed peer (the VPN
        // address under Tailscale), not the Wi-Fi address. Pia embeds this in node info.
        pthread_once(&g_manual_once, net_parse_manual_peers);
        if (g_nmanual_peers) {
            int s = socket(AF_INET, SOCK_DGRAM, 0);
            if (s >= 0) {
                struct sockaddr_in to = {.sin_len = sizeof to, .sin_family = AF_INET, .sin_port = htons(11452)}, me = {0};
                to.sin_addr.s_addr = g_manual_peers[0];
                socklen_t n = sizeof me;
                int ok = !connect(s, (struct sockaddr *)&to, sizeof to) &&
                    !getsockname(s, (struct sockaddr *)&me, &n) && me.sin_family == AF_INET && me.sin_addr.s_addr;
                close(s);
                if (ok) {
                    if (address) *address = me.sin_addr.s_addr;
                    // 100.64.0.0/10 is the mesh-VPN CGNAT range; report it so subnet logic keeps peers on-link.
                    if (mask) *mask = (ntohl(me.sin_addr.s_addr) & 0xffc00000u) == 0x64400000u
                        ? htonl(0xffc00000u) : htonl(0xffffff00u);
                    return 0;
                }
            }
        }
    }
    if (dm_net_lan_isolated()) {
        const dm_lan_hooks_t *h = net_lan_hooks();
        if (h && h->wifi_ipconfig && !h->wifi_ipconfig(address, mask)) return 0;
    }
    dm_host_mutex_lock(&g_ip_lock);
    uint64_t now = net_ms();
    if (!g_ip_at || now - g_ip_at >= 1000) { g_ip_address = g_ip_mask = 0; g_ip_found = net_ip_scan(&g_ip_address, &g_ip_mask); g_ip_at = now ? now : 1; }
    int found = g_ip_found;
    if (!found && address) *address = g_ip_address;
    if (!found && mask) *mask = g_ip_mask;
    pthread_mutex_unlock(&g_ip_lock); return found;
}
