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
# message type (4 = transport data) at the UDP payload under either.
#
# Run: nix build .#checks.x86_64-linux.wg-mesh -L
# Interactive: nix run .#checks.x86_64-linux.wg-mesh.driverInteractive
let
  # Test-only keys (they're in the store and this file; never use them).
  keys = {
    relay = { priv = "4EkHwOc8WnM+4P463JawLOV1I+y5sTmuKHPqx/XDnVE="; pub = "SMEz//uXM2eouRTYU4RVn/7JI5jDuXvpFg2G1MWaJ2M="; };
    a     = { priv = "aPjiWTgt1SdLTJK7j1ENfPMqACBofkI61gpkNJIQbEY="; pub = "5v9m77wokliEz3aSJR7902pt1EdEYyfjB1cv5UpnvF4="; };
    b     = { priv = "6I3EHEe+++MV7/VICroDtnC4HhIlMhzj06hMRjGZM3M="; pub = "9//8llT4YOZZqyFrkTgpWO/uPtZrqFa/CUzlKq0JmDA="; };
  };

  # The driver numbers nodes alphabetically: a=1, b=2, relay=3, and gives
  # node n the address 192.168.<vlan>.n.
  hosts = {
    relay = { ip = "10.101.0.1"; endpoint = "relay:51821"; publicKey = keys.relay.pub; };
    a = { ip = "10.101.0.2"; publicKey = keys.a.pub; };
    b = { ip = "10.101.0.3"; publicKey = keys.b.pub; };
  };

  node = name: vlans: extra: { pkgs, ... }: {
    imports = [ ../modules/networking/wg-mesh.nix extra ];
    virtualisation.vlans = vlans;
    environment.systemPackages = [ pkgs.wireguard-tools pkgs.tcpdump ];

    mynix.wgMesh = {
      enable = true;
      self = name;
      inherit hosts;
      stateDir = "/var/lib/wgmesh";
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
  name = "wg-mesh";

  nodes = {
    relay = node "relay" [ 1 ] { mynix.wgMesh.relay.enable = true; };
    a = node "a" [ 1 2 ] { services.avahi.settings.server.allow-interfaces = [ "eth2" ]; };
    b = node "b" [ 1 2 ] { services.avahi.settings.server.allow-interfaces = [ "eth2" ]; };
  };

  testScript = ''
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

    with subtest("everyone reaches the relay directly"):
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.1", timeout=60)
        b.wait_until_succeeds("ping -c1 -W2 10.101.0.1", timeout=60)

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
        relay.fail("timeout 8 tcpdump -ni eth1 -c1 'udp port 51822 and ((ip and udp[8:4] = 0x04000000) or (ip6 and ip6[48:4] = 0x04000000))'")

    with subtest("b leaves home: both fall back to the relay"):
        b.succeed("ip link set eth2 down")
        wait_endpoint(a, B_PUB, ":51822", 240)
        wait_endpoint(b, A_PUB, ":51822", 240)
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=180)
        b.wait_until_succeeds("ping -c1 -W2 10.101.0.2", timeout=60)

    with subtest("relayed traffic passes through wpex as ciphertext only"):
        a.execute("ping -c60 -i0.25 10.101.0.3 >/dev/null 2>&1 &")
        # WireGuard transport packets (type 4) to the relay port...
        relay.succeed("timeout 10 tcpdump -ni eth1 -c5 'udp port 51822 and ((ip and udp[8:4] = 0x04000000) or (ip6 and ip6[48:4] = 0x04000000))'")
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
        promos = "journalctl -u wg-mesh-recheck -o cat | grep -cE 'endpoint -> (192\\.168\\.2\\.|\\[2001:db8:2::)' || true"
        before = {m.name: int(m.succeed(promos).strip()) for m in (a, b)}
        b.succeed("ip link set eth2 up")
        wait_endpoint(b, A_PUB, A_LAN, 60)
        wait_endpoint(a, B_PUB, B_LAN, 60)
        # ...and a recheck started by wg-mesh-mdns did it, on either side
        # (the other follows by WireGuard roaming).
        after = {m.name: int(m.succeed(promos).strip()) for m in (a, b)}
        assert after["a"] > before["a"] or after["b"] > before["b"], (before, after)
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=30)

    for m in (a, b):
        m.log(m.succeed("journalctl -u wg-mesh-watch -u wg-mesh-recheck -u wg-mesh-mdns --no-pager -o cat | grep -v '^Started\\|^Finished\\|^Starting' || true"))
  '';
}
