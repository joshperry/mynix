# VM test for modules/networking/wg-mesh.nix.
#
#   vlan 1 "wan": relay, a, b      vlan 2 "lan": a, b
#
# relay plays liver (public endpoint + wpex). a and b are "home" hosts.
# Checks: a and b find each other by mDNS and promote to the LAN; with b's
# LAN link down they fall back to the relay (timer), which forwards only
# ciphertext; with it back up b's avahi rediscovers a and they return to the
# LAN with no manual trigger. Then a fast fallback via wg-mesh-recheck (what
# the NetworkManager hook starts) and mDNS-driven recovery again.
#
# probeEvery is an hour, so the timer can't be what brings them back to the
# LAN within the test's timeouts: only mDNS events can. avahi is limited to
# the LAN vlan (a and b also share the "wan", which real sites wouldn't).
#
# The relay resolves to IPv4 and IPv6, so packet filters match WireGuard's
# message type (4 = transport data) at the UDP payload under either, and
# only payloads the size of a mesh ping: a and b's keepalives to the relay
# host itself go through wpex by design.
#
# The same script runs against both watchers (mynix.wgMesh.watcher):
#   bash: nix build .#checks.x86_64-linux.wg-mesh -L
#   go:   nix build .#checks.x86_64-linux.wg-mesh-go -L
# Interactive: nix run .#checks.x86_64-linux.wg-mesh.driverInteractive
{ watcher ? "bash" }:
let
  # Test-only keys (they're in the store and this file; never use them).
  keys = {
    relay = { priv = "4EkHwOc8WnM+4P463JawLOV1I+y5sTmuKHPqx/XDnVE="; pub = "SMEz//uXM2eouRTYU4RVn/7JI5jDuXvpFg2G1MWaJ2M="; };
    a     = { priv = "aPjiWTgt1SdLTJK7j1ENfPMqACBofkI61gpkNJIQbEY="; pub = "5v9m77wokliEz3aSJR7902pt1EdEYyfjB1cv5UpnvF4="; };
    b     = { priv = "6I3EHEe+++MV7/VICroDtnC4HhIlMhzj06hMRjGZM3M="; pub = "9//8llT4YOZZqyFrkTgpWO/uPtZrqFa/CUzlKq0JmDA="; };
    # Enrolled on the relay mid-test; no machine runs it.
    c     = { pub = "wZyDp4KrR0hbknJ04GggcMN4gqDsBTX8ghiFM/3IWU4="; };
  };

  # The driver numbers nodes alphabetically: a=1, b=2, relay=3, and gives
  # node n the address 192.168.<vlan>.n.
  hosts = {
    relay = { ip = "10.101.0.1"; endpoint = "relay:51821"; relay = true; publicKey = keys.relay.pub; };
    a = { ip = "10.101.0.2"; publicKey = keys.a.pub; };
    b = { ip = "10.101.0.3"; publicKey = keys.b.pub; };
  };

  node = name: vlans: extra: { pkgs, lib, ... }: {
    imports = [ ../modules/networking/wg-mesh.nix extra ];
    virtualisation.vlans = vlans;
    environment.systemPackages = [ pkgs.wireguard-tools pkgs.tcpdump ];

    mynix.wgMesh = {
      enable = true;
      self = name;
      # Replace the real host table (machines' keys and 6bit.com endpoints),
      # don't merge into it.
      hosts = lib.mkForce hosts;
      stateDir = "/var/lib/wgmesh";
      inherit watcher;
      relay.host = "relay";
      watch = { settle = 15; probeEvery = 3600; };
    };
    systemd.tmpfiles.rules = [
      "d /var/lib/wgmesh 0700 root root -"
      "C /var/lib/wgmesh/mesh0.key 0600 root root - ${pkgs.writeText "${name}.key" keys.${name}.priv}"
    ];
  };
in
{
  name = if watcher == "bash" then "wg-mesh" else "wg-mesh-${watcher}";

  nodes = {
    relay = node "relay" [ 1 ] ({ lib, ... }: {
      mynix.wgMesh.relay.enable = true;
      # Enrolling a host: the same table plus c (merged with the mkForce'd
      # table above, at the same priority).
      specialisation.enroll.configuration.mynix.wgMesh.hosts = lib.mkForce {
        c = { ip = "10.101.0.4"; publicKey = keys.c.pub; };
      };
    });
    a = node "a" [ 1 2 ] { services.avahi.settings.server.allow-interfaces = [ "eth2" ]; };
    b = node "b" [ 1 2 ] { services.avahi.settings.server.allow-interfaces = [ "eth2" ]; };
  };

  testScript = ''
    # Where each watcher logs its switches. wg-meshd tags each one with
    # what started it: "(recheck)" or "(timer)".
    GO = ${if watcher == "go" then "True" else "False"}
    WATCH_UNITS = "-u wg-meshd" if GO else "-u wg-mesh-watch"
    RECHECK_UNITS = "-u wg-meshd" if GO else "-u wg-mesh-recheck"
    RECHECK_TAG = r"[^ ]* \(recheck\)" if GO else ""
    ALL_UNITS = "-u wg-meshd" if GO else "-u wg-mesh-watch -u wg-mesh-recheck -u wg-mesh-mdns"

    A_PUB = "${keys.a.pub}"
    B_PUB = "${keys.b.pub}"
    # avahi may hand back either family for a LAN peer.
    A_LAN = r"^(192\.168\.2\.1|\[2001:db8:2::1\]):51821$"
    B_LAN = r"^(192\.168\.2\.2|\[2001:db8:2::2\]):51821$"

    def endpoint(m, pub):
        out = m.succeed(f"wg show mesh0 endpoints | awk -v k='{pub}' '$1==k{{print $2}}'")
        return out.strip()

    def wait_endpoint(m, pub, want, timeout):
        m.wait_until_succeeds(
            f"wg show mesh0 endpoints | awk -v k='{pub}' '$1==k{{print $2}}' | grep -Eq '{want}'",
            timeout=timeout)
        m.log(f"endpoint for {pub[:8]}: {endpoint(m, pub)}")

    start_all()
    relay.wait_for_unit("wpex.service")
    for m in (relay, a, b):
        m.wait_for_unit("wireguard-mesh0.service")

    with subtest("everyone reaches the relay host through wpex"):
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.1", timeout=60)
        b.wait_until_succeeds("ping -c1 -W2 10.101.0.1", timeout=60)
        RELAY_PUB = "${keys.relay.pub}"
        wait_endpoint(a, RELAY_PUB, ":51822$", 5)
        wait_endpoint(b, RELAY_PUB, ":51822$", 5)

    with subtest("enrolling a host reloads wpex; relayed sessions survive"):
        # A restart would empty wpex's session table: a's and b's sessions
        # with the relay host (always through wpex) would stop passing
        # until they handshake again, and wpex would log their transport
        # data as for an unknown receiver.
        pid = relay.succeed("systemctl show -p MainPID --value wpex").strip()
        since = relay.succeed("date +%s").strip()
        relay.succeed("/run/booted-system/specialisation/enroll/bin/switch-to-configuration test")
        relay.succeed("grep -qxF '${keys.c.pub}' /etc/wpex/allow")
        relay.wait_until_succeeds("journalctl -u wpex -o cat | grep -q 'reloaded allowed keys.*allowed_keys=4'", timeout=10)
        assert relay.succeed("systemctl show -p MainPID --value wpex").strip() == pid, "wpex was restarted"
        a.succeed("ping -c3 -W1 10.101.0.1")
        b.succeed("ping -c3 -W1 10.101.0.1")
        # ...and removing it again.
        relay.succeed("/run/booted-system/bin/switch-to-configuration test")
        relay.wait_until_succeeds("journalctl -u wpex -o cat | grep -q 'reloaded allowed keys.*allowed_keys=3'", timeout=10)
        assert relay.succeed("systemctl show -p MainPID --value wpex").strip() == pid, "wpex was restarted"
        a.succeed("ping -c3 -W1 10.101.0.1")
        relay.fail(f"journalctl -u wpex --since @{since} -o cat | grep 'unknown receiver'")

    with subtest("mesh hosts resolve by name"):
        a.succeed("getent hosts b.mesh.internal | grep -q '^10.101.0.3 '")
        b.succeed("getent hosts relay.mesh.internal | grep -q '^10.101.0.1 '")
        a.succeed("getent hosts a.mesh.internal | grep -q '^10.101.0.2 '")
        a.succeed("ping -c1 -W2 relay.mesh.internal")

    with subtest("a and b advertise and find each other by mDNS"):
        a.wait_for_unit("avahi-daemon.service")
        a.wait_until_succeeds(f"avahi-browse -rpt _wgmesh._udp | grep '^=;eth2;' | grep -F '\"key={B_PUB}\"' | grep -q ';51821;'", timeout=60)
        b.wait_until_succeeds(f"avahi-browse -rpt _wgmesh._udp | grep '^=;eth2;' | grep -F '\"key={A_PUB}\"' | grep -q ';51821;'", timeout=60)

    with subtest("a and b promote each other to the LAN"):
        # Shortly after boot: well inside staleAfter, so it can't be the timer.
        wait_endpoint(a, B_PUB, B_LAN, 20)
        wait_endpoint(b, A_PUB, A_LAN, 20)
        a.succeed("ping -c3 -W2 10.101.0.3")

    with subtest("LAN traffic does not touch the relay"):
        a.execute("ping -c40 -i0.25 10.101.0.3 >/dev/null 2>&1 &")
        relay.fail("timeout 8 tcpdump -ni eth1 -c1 'udp port 51822 and ((ip and udp[8:4] = 0x04000000 and udp[4:2] > 100) or (ip6 and ip6[48:4] = 0x04000000 and ip6[44:2] > 100))'")

    with subtest("an idle LAN pair stays on the LAN"):
        # Only one side of an idle pair sends keepalives (WireGuard restarts
        # the timer on received packets too), so the other's receive counter
        # stands still. Past staleAfter (60s) twice over, neither may fall
        # back: the watcher's ping through the tunnel proves the path.
        since = {m: m.succeed("date +%s").strip() for m in (a, b)}
        a.succeed("sleep 140")
        wait_endpoint(a, B_PUB, B_LAN, 1)
        wait_endpoint(b, A_PUB, A_LAN, 1)
        for m in (a, b):
            m.fail(f"journalctl {WATCH_UNITS} --since @{since[m]} -o cat | grep 'endpoint ->'")

    with subtest("b leaves home: both fall back to the relay"):
        b.succeed("ip link set eth2 down")
        wait_endpoint(a, B_PUB, ":51822", 240)
        wait_endpoint(b, A_PUB, ":51822", 240)
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=180)
        b.wait_until_succeeds("ping -c1 -W2 10.101.0.2", timeout=60)

    with subtest("relayed traffic passes through wpex as ciphertext only"):
        a.execute("ping -c60 -i0.25 10.101.0.3 >/dev/null 2>&1 &")
        # WireGuard transport packets (type 4) to the relay port...
        relay.succeed("timeout 10 tcpdump -ni eth1 -c5 'udp port 51822 and ((ip and udp[8:4] = 0x04000000 and udp[4:2] > 100) or (ip6 and ip6[48:4] = 0x04000000 and ip6[44:2] > 100))'")
        # ...and no ICMP visible on the relay: the pings are inside them.
        relay.fail("timeout 8 tcpdump -ni any -c1 icmp")

    with subtest("b comes home: mDNS brings both back to the LAN"):
        b.succeed("ip link set eth2 up")
        # b rediscovers a and promotes it; a follows by WireGuard roaming.
        wait_endpoint(b, A_PUB, A_LAN, 60)
        wait_endpoint(a, B_PUB, B_LAN, 60)
        a.succeed("ping -c3 -W2 10.101.0.3")

    with subtest("network change: recheck falls back without waiting"):
        b.succeed("ip link set eth2 down")
        a.succeed("wg-mesh-recheck --wait")
        b.succeed("wg-mesh-recheck --wait")
        # staleAfter is 60s; the timer alone could not get here this fast.
        wait_endpoint(a, B_PUB, ":51822", 10)
        wait_endpoint(b, A_PUB, ":51822", 10)
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=30)

    with subtest("back home again: mDNS, no manual trigger"):
        # Stay away long enough that nothing in flight can carry it back.
        b.sleep(20)
        # Packets b encrypted for a's LAN address just before its link went
        # down are held by the kernel and go out the moment it's back up;
        # still under the session's keys, a accepts them and roams straight
        # back to the LAN. Correct, but not what this step tests (a host back
        # after minutes, not seconds): re-key both sides over the relay so
        # those packets no longer authenticate.
        a.succeed(f"wg set mesh0 peer {B_PUB} remove; wg set mesh0 peer {B_PUB} allowed-ips 10.101.0.3/32 endpoint relay:51822 persistent-keepalive 25")
        b.succeed(f"wg set mesh0 peer {A_PUB} remove; wg set mesh0 peer {A_PUB} allowed-ips 10.101.0.2/32 endpoint relay:51822 persistent-keepalive 25")
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=60)
        assert ":51822" in endpoint(a, B_PUB), endpoint(a, B_PUB)
        assert ":51822" in endpoint(b, A_PUB), endpoint(b, A_PUB)
        promos = f"journalctl {RECHECK_UNITS} -o cat | grep -cE 'endpoint -> (192\\.168\\.2\\.|\\[2001:db8:2::){RECHECK_TAG}' || true"
        before = {m.name: int(m.succeed(promos).strip()) for m in (a, b)}
        b.succeed("ip link set eth2 up")
        wait_endpoint(b, A_PUB, A_LAN, 60)
        wait_endpoint(a, B_PUB, B_LAN, 60)
        # ...and a recheck started by wg-mesh-mdns did it, on either side
        # (the other follows by WireGuard roaming).
        after = {m.name: int(m.succeed(promos).strip()) for m in (a, b)}
        assert after["a"] > before["a"] or after["b"] > before["b"], (before, after)
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=30)

    with subtest("relay name unresolvable: peer kept, cached address used"):
        # A freshly joined network often has no DNS yet when NetworkManager
        # fires. Seen on mantissa: the switch removed the peer, then failed
        # to resolve the relay, leaving no peer at all.
        b.succeed("echo '127.0.0.1 localhost' > /tmp/hosts.empty && mount --bind /tmp/hosts.empty /etc/hosts")
        b.fail("getent ahosts relay")
        b.succeed("rm -f /run/wg-mesh/relay-addr")
        b.succeed("ip link set eth2 down")
        b.succeed("wg-mesh-recheck --wait")
        # No address to switch to: the peer stays as it was.
        b.succeed(f"wg show mesh0 peers | grep -qF '{A_PUB}'")
        wait_endpoint(b, A_PUB, A_LAN, 5)
        # With liver's last known address cached, it falls back on that.
        b.succeed("echo 192.168.1.3 > /run/wg-mesh/relay-addr")
        b.succeed("wg-mesh-recheck --wait")
        wait_endpoint(b, A_PUB, r"^192\.168\.1\.3:51822$", 10)
        b.succeed("umount /etc/hosts")
        b.succeed("ip link set eth2 up")
        wait_endpoint(b, A_PUB, A_LAN, 60)
        wait_endpoint(a, B_PUB, B_LAN, 60)

    if GO:
        with subtest("no network at all: LAN peers are left alone"):
            # Mid-resume: no route to the peer's LAN address, nor to the
            # relay. Moving to the relay would only cost a switch back.
            # (The bash watcher moves; wg-meshd tells this apart.)
            wait_endpoint(b, A_PUB, A_LAN, 60)
            b.succeed("for l in eth0 eth1 eth2; do ip link set $l down; done")
            b.succeed("wg-mesh-recheck --wait")
            wait_endpoint(b, A_PUB, A_LAN, 1)
            b.succeed("journalctl -u wg-meshd -o cat | grep -q 'no route to .* or the relay; endpoint unchanged'")
            b.succeed("for l in eth0 eth1 eth2; do ip link set $l up; done")
            wait_endpoint(b, A_PUB, A_LAN, 60)
            wait_endpoint(a, B_PUB, B_LAN, 60)
            a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=60)

    with subtest("only the mover rechecks: the stationary side follows in seconds"):
        # mantissa leaving home: its NetworkManager hook moves it to the
        # relay at once, but signi has no reason to recheck and nothing
        # relayed, so wpex doesn't know where signi is.
        b.succeed("ip link set eth2 down")
        b.succeed("wg-mesh-recheck --wait")
        # Well inside staleAfter (60s): a's own timer can't be what moves it.
        wait_endpoint(a, B_PUB, ":51822$", 20)
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=20)
        b.succeed("ip link set eth2 up")
        wait_endpoint(b, A_PUB, A_LAN, 60)
        wait_endpoint(a, B_PUB, B_LAN, 60)

    for m in (a, b):
        m.log(m.succeed(f"journalctl {ALL_UNITS} --no-pager -o cat | grep -v '^Started\\|^Finished\\|^Starting' || true"))
  '';
}
