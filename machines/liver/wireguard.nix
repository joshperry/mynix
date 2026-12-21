{ ... }:
# WireGuard hub for liver's private links. kago is behind Starlink CGNAT, so
# it dials in here and keeps the tunnel open; nothing reaches kago otherwise.
#   10.100.0.1  liver
#   10.100.0.2  kago
# Private keys are generated on each host on first start and never leave it.
{
  networking.wireguard.interfaces.wg0 = {
    ips = [ "10.100.0.1/24" ];
    listenPort = 51820;
    privateKeyFile = "/var/lib/wireguard/wg0.key";
    generatePrivateKeyFile = true;
    # Public key, readable without root, for configuring the other side.
    postSetup = "wg show wg0 public-key > /var/lib/wireguard/wg0.pub";
    peers = [ ];
  };

  networking.firewall.allowedUDPPorts = [ 51820 ];
}
