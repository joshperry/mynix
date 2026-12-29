# VM test for modules/networking/wg-mesh.nix.
#
#   vlan 1 "wan": relay, a, b      vlan 2 "lan": a, b
#
# relay plays liver (public endpoint + wpex). a and b are "home" hosts.
# Checks: a and b promote each other to the LAN; with b's LAN link down they
# fall back to the relay, which forwards only ciphertext; with it back up
# they return to the LAN. Then the same both ways via wg-mesh-recheck (what
# the NetworkManager hook starts), which must not wait out staleAfter.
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
    a = { ip = "10.101.0.2"; site = "home"; lanEndpoint = "a.lan:51821"; publicKey = keys.a.pub; };
    b = { ip = "10.101.0.3"; site = "home"; lanEndpoint = "b.lan:51821"; publicKey = keys.b.pub; };
  };

  node = name: vlans: extra: { pkgs, ... }: {
    imports = [ ../modules/networking/wg-mesh.nix extra ];
    virtualisation.vlans = vlans;
    networking.hosts = {
      "192.168.2.1" = [ "a.lan" ];
      "192.168.2.2" = [ "b.lan" ];
    };
    environment.systemPackages = [ pkgs.wireguard-tools pkgs.tcpdump ];

    mynix.wgMesh = {
      enable = true;
      self = name;
      inherit hosts;
      stateDir = "/var/lib/wgmesh";
      relay.host = "relay";
      watch = { settle = 15; probeEvery = 20; };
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
    a = node "a" [ 1 2 ] { };
    b = node "b" [ 1 2 ] { };
  };

  testScript = ''
    A_PUB = "${keys.a.pub}"
    B_PUB = "${keys.b.pub}"

    def endpoint(m, pub):
        out = m.succeed(f"wg show mesh0 endpoints | awk -v k='{pub}' '$1==k{{print $2}}'")
        return out.strip()

    def wait_endpoint(m, pub, want, timeout):
        m.wait_until_succeeds(
            f"wg show mesh0 endpoints | awk -v k='{pub}' '$1==k{{print $2}}' | grep -q '{want}'",
            timeout=timeout)
        m.log(f"endpoint for {pub[:8]}: {endpoint(m, pub)}")

    start_all()
    relay.wait_for_unit("wpex.service")
    for m in (relay, a, b):
        m.wait_for_unit("wireguard-mesh0.service")

    with subtest("everyone reaches the relay directly"):
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.1", timeout=60)
        b.wait_until_succeeds("ping -c1 -W2 10.101.0.1", timeout=60)

    with subtest("a and b promote each other to the LAN"):
        wait_endpoint(a, B_PUB, "192.168.2.2:51821", 120)
        wait_endpoint(b, A_PUB, "192.168.2.1:51821", 120)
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

    with subtest("b comes home: back to the LAN"):
        b.succeed("ip link set eth2 up")
        wait_endpoint(a, B_PUB, "192.168.2.2:51821", 180)
        wait_endpoint(b, A_PUB, "192.168.2.1:51821", 180)
        a.succeed("ping -c3 -W2 10.101.0.3")

    with subtest("network change: recheck falls back without waiting"):
        b.succeed("ip link set eth2 down")
        a.succeed("systemctl start wg-mesh-recheck.service")
        b.succeed("systemctl start wg-mesh-recheck.service")
        # staleAfter is 60s; the timer alone could not get here this fast.
        wait_endpoint(a, B_PUB, ":51822", 10)
        wait_endpoint(b, A_PUB, ":51822", 10)
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=30)

    with subtest("network change: recheck returns to the LAN without backoff"):
        b.succeed("ip link set eth2 up")
        a.wait_until_succeeds("ping -c1 -W1 192.168.2.2", timeout=10)
        a.succeed("systemctl start wg-mesh-recheck.service")
        b.succeed("systemctl start wg-mesh-recheck.service")
        wait_endpoint(a, B_PUB, "192.168.2.2:51821", 10)
        wait_endpoint(b, A_PUB, "192.168.2.1:51821", 10)
        a.wait_until_succeeds("ping -c1 -W2 10.101.0.3", timeout=30)

    for m in (a, b):
        m.log(m.succeed("journalctl -u wg-mesh-watch -u wg-mesh-recheck --no-pager -o cat | grep endpoint || true"))
  '';
}
