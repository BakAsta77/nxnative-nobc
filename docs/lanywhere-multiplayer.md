# Sword LANywhere transport (2026-12-23, branch lanywhere-multiplayer)

Valerie plan as approved: normal LDN discovery/join, packets through a private
relay room with virtual IPs, node/station identity preserved, reconnects handled.
Implemented as `DM_NETWORK=lanywhere` on top of the relay patch. Local only:
`work/lanywhere-patch/patched/` + `work/lanywhere-patch/lanywhere-multiplayer.patch`
(vs `work/source-patch/orig`, applies clean; 5 files, only 3 differ from relay-patch:
`dm/host/hle_net_backend.c`, `dm/host/hle_ldn.c`, `dm/host/net_socket.h`).

## Protocol findings (real, documented — no guessed constants)

Source: github.com/augustocco/lanywhere `docs/PROTOCOL.md` + `server/relay/server.js`
+ README, read 2026-12-23 via GitHub. LANywhere is an ldn_mitm fork; its room
server is public, Node.js, no dependencies, self-hostable (`node server.js --port 11460`).

- Port **11460 TCP (control) + UDP (game data)**, all integers little-endian.
- Room: 6-char code (A–Z minus I/O, 2–9), ≤8 members, seats 0..7. Current clients
  (features bit0 in CREATE/JOIN) get a server-unique **10.13.x.x/16** vip, broadcast
  10.13.255.255 (the old 10.114.0.x/24 is only for pre-features clients).
- TCP frames `u16le len | u8 type | body`: CREATE 0x01 {u64le game, nick[32], u8 feat},
  JOIN 0x02 {code[6], nick[32], u64le game, u8 feat}, LEAVE 0x03,
  RELAY 0x04 {u8 dest|0xFF, payload}, PING 0x05 (5 s; server drops after 20 s idle),
  RESUME 0x06 {u32le token, code[6]}, PUBLISH 0x07, FIND 0x08.
  Server: ROOM 0x81 {code, u8 seat, u32le ip, u32le token, u64le game, members},
  MEMBER_JOINED 0x82, MEMBER_LEFT 0x83, RELAY 0x84 {u8 src, payload},
  ERROR 0x85 {u8 code, text} (1 no room, 2 full, 3 other game, 5 resume seat gone,
  6 monthly cap, 7 rate limit, 8 update client), PONG 0x86, GROUPS 0x87.
  IPs are host-order numerics written LE.
- UDP datagrams `u32le magic 0x594E414C ("LANY") | u8 type | body`:
  REGISTER 0x01 / KEEPALIVE 0x03 {u32le token}, DATA 0x02 {token, u32le dst_ip,
  u16le src_port, u16le dst_port, payload ≤1472}; REGISTERED 0x81,
  DATA 0x82 {u32le src_ip, ports, payload}. Server identifies sender by token,
  accepts UDP only from the TCP connection's public IP, forwards unicast to the
  member owning dst_ip, broadcast to all other registered members.
- **LDN control rides TCP RELAY** as `u8 LdnMsg` + payload: 1 SCAN,
  2 SCAN_RESP (NetworkInfo 0x480), 3 CONNECT (NodeInfo 0x40), 4 SYNC (NetworkInfo),
  5 DISCONNECT — exactly hle_ldn.c's existing payloads, type = ldn_mitm type + 1.
- **Reconnect:** TCP drop without LEAVE keeps seat/ip/token 60 s server-side;
  client retries RESUME every 2 s for 55 s and re-registers UDP. Same vip ⇒ same
  LDN node identity (MAC is derived from vip in hle_ldn.c).
- Public server: README gives **129.38.114.182** as its LAN Play gateway (UDP 11451
  for Ryujinx); same host is assumed for 11460 — **not verified from this VM**
  (synthetic/proxied networking). Override with DM_LANYWHERE_SERVER. Server limits:
  12 conns/IP, per-minute 10 CREATE / 30 JOIN+RESUME / 120 FIND, monthly traffic cap.
- Open groups (PUBLISH/FIND, public listing) exist; **not implemented here** —
  private-room SCAN over RELAY is the discovery path. Emulators in open groups via
  the LAN Play gateway are therefore out of scope for this build.

## Implementation

Reuses relay mode's virtual guest-UDP sockets + `ldn_relay_handler` state machine
(`dm_net_relay_enabled()` now covers both virtual transports); only the wire differs.

- Supervisor thread (hle_net_backend.c LANywhere core): resolve/connect TCP+UDP,
  CREATE/JOIN/RESUME hello, PING 5 s, UDP REGISTER q1 s until REGISTERED then
  KEEPALIVE 5 s, member seat→vip table, MEMBER_LEFT also drops that LDN node on AP.
- Reconnect: RESUME q2 s inside the 60 s grace (55 s window), then fresh JOIN/CREATE;
  initial-connect failures back off 1→30 s. ERROR 5 clears token (fresh seat/vip possible).
- LDN: `ldn_relay_send_frame` sends LdnMsg over TCP RELAY (dest = seat by vip,
  0xFF for scan broadcast); inbound RELAY is re-encoded as an ldn_mitm frame into the
  same handler. Scan/connect/sync/disconnect semantics unchanged from relay mode.
- Guest UDP: DATA channel, payload cap 1472 (larger datagrams dropped + logged);
  inbound dst is not carried by the protocol, delivered as unicast to our vip.
  Guest TCP stays loopback-only (same caveat as relay mode).
- vip is server-assigned: `dm_relay_start` waits ≤8 s (throttled 30 s) for ROOM so
  ipconfig/LDN/Pia see the real 10.13.x.x/16. Nick from DM_LANYWHERE_NICK/DM_USER,
  never the console user name beyond what the game itself sends.

## Env (both phones, different DM_USER/nick)

Host phone (creates the room; code appears in log `lanywhere: joined room XXXXXX`):
```
DM_NETWORK=lanywhere
# DM_ROOM unset (or DM_ROOM=create)
DM_LANYWHERE_NICK=Banana
```
Joiner phone (after host shares the 6-letter code):
```
DM_NETWORK=lanywhere
DM_ROOM=XXXXXX
DM_LANYWHERE_NICK=Valerie
```
Optional: `DM_LANYWHERE_SERVER=host:11460` (default 129.38.114.182:11460),
`DM_LANYWHERE_GAME_ID=0x...` (default 0 = no game check; set both sides equal if used).
Invalid DM_ROOM (not 6 chars) logs a warning and creates a room instead.

## Verification (done locally)

- `gcc -fsyntax-only -Wall -Wextra` clean for hle_net_backend.c + hle_ldn.c with
  Darwin stub headers (not the real iOS toolchain).
- Two-process Linux test vs the **real upstream server.js** (local copy; only change:
  UDP replies via connected sockets bound to 11460, because this VM's sandbox blocks
  unconnected UDP sendto — wire identical): host CREATE → code → joiner JOIN →
  both UDP REGISTERED → LDN scan found host → connect accepted → sync 2/8 nodes →
  guest UDP ping/pong both ways on port 12345 → host NetworkInfo shows joiner node
  connected with its vip/nick. Reconnect/backoff observed when server was killed
  mid-test (`control connection lost, reconnect in 2000ms (RESUME)`).
- Patch applies cleanly to source-patch/orig and reproduces patched/ byte-for-byte.
- NOT tested: public server reachability, iOS build, device, real Sword session,
  RESUME seat reclaim against a live server (code follows PROTOCOL.md), NAT types.

## Test plan: discovery → join → synchronized trade

1. CI/build IPA from lanywhere-patch (needs push/branch approval first — not done).
   Verify IPA contains "lanywhere" string, host-only, no RomFS.
2. Host phone env above → launch Sword → Y-Comm → Link Trade (local). Log must show
   `CREATE room`, `joined room <CODE> seat 0 vip 10.13.x.x/16`, `UDP registered`.
   Share CODE out of band.
3. Joiner env with DM_ROOM=CODE → Y-Comm Link Trade search. Log: `JOIN room`,
   seat 1, `UDP registered`, `ldn: relay scan ... matched=1`, host log
   `relay station 10.13.x.x accepted`, joiner `relay connected ... (2/8 nodes)`.
4. Discovery check: each phone sees the other's trainer in Y-Comm local list.
   If scan matched=0: check both logs for server ERROR (1 = wrong/expired code —
   host must create first and stay in game; 6 = monthly cap; 7 = rate limit),
   then try DM_LANYWHERE_SERVER fallback / self-hosted server.
5. Join + synchronized trade: enter Link Trade with link code, both pick a Pokémon,
   confirm simultaneously; trade must complete and both return to Y-Comm with the
   swapped Pokémon (save check). Repeat once host↔joiner swapped roles.
6. Reconnect drill (separate session, before trading): joiner toggles Wi-Fi off/on
   ~10 s in Y-Comm; log should show RESUME and `resumed room <CODE> seat 1` with the
   **same vip**, LDN session survives or cleanly re-scans. >60 s outage = new seat/vip,
   expect to rejoin the LDN group.
7. Capture both logs + screenshots at each stage; note latency feel in trade confirm.

## Risks / blockers

- Public server is a third-party beta service: uptime, monthly traffic cap (ERROR 6),
  latency (single region), and terms are outside our control. Self-hosting is one
  Node file if needed (needs TCP+UDP 11460 open, UDP fragments allowed).
- Default server IP assumption (129.38.114.182:11460) unverified; first device test
  doubles as the check. DNS name, if any, unknown — env override ready.
- No encryption/auth beyond room code + token; server sees nicknames, room codes,
  game traffic metadata/payloads. Private code is the only gate (plus Pia link code).
- Guest UDP >1472 B dropped (protocol cap); guest TCP/multicast don't traverse.
  If Sword 1.3.2 Y-Comm needs either, it will show in the trade test.
- Host leaving ends the LDN group for everyone (local-wireless semantics).
- Launcher UI for room code/nick is a follow-up; env file for now (same as relay mode).
