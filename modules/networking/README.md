# wg-mesh

A WireGuard mesh between our hosts. Every pair of hosts gets a direct WireGuard
session. Two hosts on the same LAN talk over the LAN. Otherwise they go through
a relay on liver, which forwards the encrypted packets without decrypting them.

| File | What it is |
|---|---|
| `wg-mesh.nix` | The module (`mynix.wgMesh`) |
| `wg-mesh-hosts.nix` | The host table: mesh address, public key, and liver's public endpoint |
| `../../packages/tools/wpex.nix` | wpex, the relay |
| `../../tests/wg-mesh.nix` | NixOS VM test (`checks.x86_64-linux.wg-mesh`) |

Hosts enable it with `mynix.wgMesh.enable = true;`. liver also sets
`relay.enable`. Hosts with an ephemeral `/` set `stateDir` to somewhere under
`/persist`.

## Layout

- **Interface:** `mesh0`, `10.101.0.0/24`, WireGuard on UDP 51821.
- **Relay:** wpex on liver, `6bit.com:51822`.
- **Names:** every enrolled host is `<name>.mesh.internal`, written into
  `/etc/hosts` from the host table. There's no resolver to go down, and the
  names can't drift from the keys. `.internal` is ICANN's reserved private-use
  TLD.
- **Firewall:** only the WireGuard port is open, and WireGuard doesn't answer
  unauthenticated packets, so the open port gives nothing away. Services on the
  mesh stay closed until a host opens them on
  `networking.firewall.interfaces.mesh0`. Examples: mantissa opens sshd only
  there, and signi opens immich ML on 3003.

## How a packet finds its way

Every peer is a single `/32` route on every host, and that never changes.
Moving a peer between the LAN and the relay changes only its WireGuard
**endpoint**.

1. **liver** has a static public endpoint and is always dialled directly. In
   practice the other hosts reach liver *through wpex*. wpex can only pass a
   handshake to a host whose address it has already seen in a handshake. Keeping
   a live session through wpex on every host means that when one side of a pair
   moves to the relay, wpex can reach the other side straight away. Before this,
   the host that stayed put took about 70s to follow.
2. **Two non-public hosts** (signi, kago, mantissa) start with *no endpoint*.
   Nix sets only the key and the allowed IP. A peer unit that needs DNS fails
   if it starts before the network, and then stays failed. The watcher picks
   the path instead:
   - **LAN**, if the peer is advertising its key over mDNS on one of our links
     and answers a ping;
   - **relay** otherwise. The relay always resolves, wherever the host is.
3. Changing a peer's path removes it and adds it back. That drops the session
   and forces a fresh handshake over the new path, which wpex needs to see.
   WireGuard's roaming then moves the *other* side's endpoint to wherever
   authenticated packets come from, so usually only one side has to act.

### LAN discovery (mDNS)

Each non-public host advertises `_wgmesh._udp` on port 51821, with
`key=<pubkey>` and `ip=<mesh ip>` in the TXT record. mDNS isn't authenticated,
but here it only chooses which address to *try*; the WireGuard handshake does
the authenticating. The watcher looks up the IPv4 address on purpose, because
avahi often returns a temporary IPv6 address, and those rotate. It pings the
address first, because avahi's cache can outlive a host that left by about
2 minutes. avahi is turned off on `mesh0` itself, since discovery over the
mesh would be circular.

### What moves peers

Two implementations of the same logic, chosen with `mynix.wgMesh.watcher`:

- **`bash`** (the default for now): the scripts in the module, run by the
  units in the table below.
- **`go`**: [wg-meshd](https://github.com/nuketownada/wg-meshd), one daemon
  (`wg-meshd.service`) doing the same over wgctrl, avahi's D-Bus API, netlink
  (address and default-route changes on any link but the mesh, in place of the
  NetworkManager hook, so kago gets rechecks too) and raw ICMP. State lives in
  memory and every lookup has a timeout. It logs each switch as
  `<peer>: endpoint -> <addr> (recheck|timer)`. `wg-mesh-recheck [--wait]`
  works the same with either.

The bash units:

| Unit | When it runs | What it does |
|---|---|---|
| `wg-mesh-mdns` | A mesh service appears on a link | Starts a recheck |
| `wg-mesh-recheck` | NetworkManager reports up, DHCP change or connectivity change; after a peer unit starts; or by hand | Promotes relayed peers found on a link. Moves a LAN peer whose address stopped answering back to the relay. Tries up to 3 more times over about 10s while avahi catches up. |
| `wg-mesh-watch` (timer, every 15s) | Backstop | LAN peer quiet for `staleAfter` *and* not answering a ping through the tunnel → relay. Relayed peer → look for it on the LAN every `probeEvery`, doubling after each failed LAN attempt, up to 1h. |

Both units run the same script, under a lock. A recheck request that arrives
during a pass starts another pass, so a network change is never judged by a
pass that started before it. The relay's address is cached in
`/run/wg-mesh/relay-addr`, because a network you've just joined often has no
DNS yet when NetworkManager fires.

Tunables (`mynix.wgMesh.watch`):

| Option | Default | Meaning |
|---|---|---|
| `staleAfter` | 60s | Silence after which a LAN path is suspect |
| `settle` | 30s | Wait after a switch before judging it |
| `probeEvery` | 300s | Base interval for retrying the LAN while relayed |

Measured on real hosts (mantissa moving between the home LAN and a phone
tether):

- **leaving:** about 13–19s, which is WireGuard's 5s retransmit plus one round
  of wpex's cookie exchange;
- **returning:** about 3–6s.

### The relay (wpex)

wpex never decrypts anything; it routes on the plaintext header fields every
WireGuard message carries:

- **Transport data and handshake responses** carry the receiver's random
  32-bit session index. wpex remembers which address sent each index and
  forwards by it.
- **Handshake initiations** have no receiver index yet. What they do carry is
  `mac1`, keyed to the *recipient's* public key, so wpex (which knows every
  enrolled key from its allowlist) can tell who an initiation is for.

**Directed forwarding.** wpex learns which address each public key is at from
the handshakes it relays, so an initiation goes only to its recipient:

1. An initiation from address X has a `mac1` for A, so it's addressed to A.
   wpex notes "this initiation, sender index i, is for A".
2. A response from Y answers sender index i, so Y is A. Its own `mac1` names
   the initiator B, and index i says B is at X.
3. wpex treats the mapping as confirmed only once transport data flows on the
   new session. The session indices are random and visible only on the path,
   so an off-path attacker can't forge their way into the table. Transport
   data keeps the mappings fresh and follows roaming.

An initiation for a key with no confirmed address, or one whose last directed
initiation went unanswered (the recipient moved), falls back to wpex's old
behaviour: copy it to every known address. `--broadcast-rate` still caps that
fallback. Without an allowlist wpex can't match keys and always broadcasts,
but the module always gives it one.

Before this, every initiation went to every connected host. That gave an
attacker able to pass the cookie check an amplification factor equal to the
host count, and every host saw (and dropped) every other pair's handshakes.

**Reloading keys.** The allowlist is `/etc/wpex/allow`, one key per line,
written from the host table (`--allow-file`). When a switch changes it, the
unit is reloaded, not restarted: wpex re-reads the file on SIGHUP and swaps
the keys in place, keeping its session table. A restart would empty that
table, and every relayed session would have to handshake again; a host that
isn't initiating stays unreachable through the relay until it does (kago took
about 2 minutes). A file that fails to parse or has no keys is rejected and
the old keys stay in use, since an empty allowlist makes wpex an open relay.

Both changes, plus Go 1.27 and current dependencies, are on the `nuketown`
branch of `github.com/nuketownada/wpex`, packaged in
`packages/tools/wpex.nix`.

## Why it is built this way

- **Kernel WireGuard and a relay that never decrypts.** wpex routes stock
  WireGuard packets by session index, so relayed traffic stays end-to-end
  encrypted between the two hosts. liver only ever sees ciphertext and holds no
  keys but its own.
- **The relay has an allowlist.** wpex without one will relay for anyone,
  which makes it an open amplifier. The module gives it every enrolled key,
  and doesn't start wpex at all until at least one host is enrolled.
- **Keepalives don't prove a path, so ping before demoting.** Every peer sends
  keepalives every 25s, which keeps NAT mappings and wpex's session table
  fresh. But WireGuard restarts the keepalive timer on packets *received* as
  well as sent. Between two idle hosts only one side ends up sending, so the
  other side's receive counter stands still on a path that works. kago and
  mantissa flapped between LAN and relay every ~2.5 min until the watcher
  started pinging the peer's mesh address before demoting. Never judge a path
  dead from the receive counter alone. The last-handshake time is no better:
  it only renews every 2 minutes.
- **No endpoint from nix for hosts that switch.** At boot mantissa's peer units
  ran before its Wi-Fi was up, failed on DNS, and stayed failed. liver's peer
  *does* need its name resolved, so it runs in refresh mode
  (`dynamicEndpointRefreshSeconds`) and keeps retrying until the name resolves.
- **Static host table, no DNS zone.** The table is reviewed in git, and both the
  keys and the names come from it. If phones ever join, a DNS zone can be
  generated from the same table.

## Operating it

```sh
sudo wg show mesh0                     # peers, endpoints, last handshake
sudo wg show mesh0 endpoints           # :51822 = via the relay
journalctl -u wg-mesh-watch -u wg-mesh-recheck -o cat | grep 'endpoint ->'
sudo wg-mesh-recheck --wait            # re-test LAN paths now
avahi-browse -rpt _wgmesh._udp         # who is advertising on our links
```

Watcher state lives in `/run/wg-mesh/<peer>.*`: last receive count, last switch,
last probe, and the backoff.

### Enrolling a host

1. Add it to `wg-mesh-hosts.nix` with a mesh `ip` and no key yet, enable the
   mesh on it, and switch. The private key is generated in `stateDir`, which
   must persist.
2. Copy `<stateDir>/mesh0.pub` (world-readable) into its `publicKey`.
3. Redeploy liver and every enrolled host. On liver the new key reloads wpex;
   relayed sessions carry on.

Hosts with `publicKey = null` are left out everywhere, both as peers and from
the relay's allowlist.

### Deploying

A switch that changes peer units removes the peers and adds them back. If you
are deploying *over the mesh*, detach the switch (`setsid nohup sudo …
switch-to-configuration switch &`) so the session dropping doesn't kill it.
Detach on liver too: adding a WireGuard interface there restarts dhcpcd and
drops eth0 for a few seconds.

## Tests

`tests/wg-mesh.nix` is a NixOS VM test with three machines:

```
vlan 1 "wan": relay, a, b        vlan 2 "lan": a, b
```

`relay` plays liver (public endpoint plus wpex); `a` and `b` are home hosts.
avahi is limited to the LAN vlan, and `probeEvery` is an hour, so only mDNS
events can bring the hosts back to the LAN within the test's timeouts. The
test replaces the real host table with `mkForce` and uses its own throwaway
keys; the real keys and 6bit.com endpoints would stall the VMs.

The same script runs against both watchers: `wg-mesh` (bash) and `wg-mesh-go`
(wg-meshd).

```sh
# run it (a few minutes; -L streams the log)
nix build .#checks.x86_64-linux.wg-mesh -L
nix build .#checks.x86_64-linux.wg-mesh-go -L

# again after a pass (the result is cached otherwise)
nix build .#checks.x86_64-linux.wg-mesh -L --rebuild

# interactive Python driver: start_all(), a.shell_interact(), ...
nix run .#checks.x86_64-linux.wg-mesh.driverInteractive
```

`nix flake check` runs it as well. Subtests, in order:

1. everyone reaches the relay host through wpex
2. enrolling a host reloads wpex (same process, new key in the allow
   file) and sessions already running through it keep passing; removing it
   again does the same
3. mesh hosts resolve by name
4. a and b advertise and find each other by mDNS
5. a and b promote each other to the LAN, quicker than the timer could
6. LAN traffic doesn't touch the relay (tcpdump on the relay sees no transport
   packets)
7. an idle LAN pair stays on the LAN for 140s, more than twice `staleAfter`
   (the keepalive-asymmetry regression)
8. b leaves home: both fall back to the relay (timer)
9. relayed traffic passes through wpex as ciphertext only (no ICMP visible on
   the relay)
10. b comes home: mDNS brings both back to the LAN
11. fast fallback through `wg-mesh-recheck` (what the NetworkManager hook does)
12. back home again, driven by mDNS with no manual trigger
13. relay name can't be resolved: the peer is kept, and the cached address is
    used
14. only the host that moved rechecks; the one that stayed follows within
    seconds

When you change the watcher, add a subtest that fails on the old behaviour
before fixing it. That's how the idle-pair subtest was written.

## To do

Deferred: each one adds moving parts the mesh doesn't need yet.

### Just-in-time peers (enrolling without redeploying everyone)

**Why:** today a new host only works after every host is redeployed with its
key. That's cheap with four machines, but not once phones or other people's
devices join.

**How:** the technique from fly.io's [JIT WireGuard
peers](https://fly.io/blog/jit-wireguard-peers/). Linux WireGuard silently
drops an initiation from an unknown key, so a small daemon on each host:

1. catches initiations with a packet socket and the BPF filter
   `udp dst port 51821 and udp[8] = 1` (the first byte after the UDP header is
   the message type; 1 is an initiation);
2. runs the first step of the Noise handshake with the host's own private key,
   read over netlink, to decrypt the initiator's static public key. Only the
   recipient can do this; wpex can't;
3. checks that key against a trusted source: a registry on liver fetched over
   the mesh, or keys signed by an enrollment key kept in sops;
4. installs the peer with the captured source address and port as its endpoint,
   so the kernel initiates back and the handshake completes without waiting
   for the client's retry (Jason Donenfeld's trick, per the post). Idle JIT
   peers are removed after a while.

The static table in `wg-mesh-hosts.nix` stays the source for the fleet's own
hosts; JIT is for devices added outside nix.

### Hole punching using wpex's view of each host's public address

**Why:** two hosts at two different sites (both behind NAT) currently talk
through liver. A direct path would be lower latency and keep the traffic off
Linode. Phone tethers are usually carrier-grade NAT, where punching fails, so
the common away case wouldn't gain much today.

**How:** every host keeps a session to liver through wpex from UDP 51821, so
wpex already sees each host's NAT mapping *for the WireGuard port itself*.
That's exactly what an ordinary STUN client can't learn, because kernel
WireGuard owns that socket. It's how this avoids moving WireGuard into
userspace like Tailscale does.

1. wpex (or a small service beside it on liver) answers, over the mesh, "where
   do you see B?" from the key-to-address map it keeps for directed
   forwarding.
2. Both watchers set their peer's endpoint to that public address at about the
   same time. Behind NATs that keep one mapping for every destination (most
   home routers), each side's packets open the way for the other.
3. The watcher gains a state between LAN and relay: LAN first, then direct
   public, then relay, with the same ping check before demoting.

An Android app using native WireGuard plus this discovery protocol could
follow the same model.
