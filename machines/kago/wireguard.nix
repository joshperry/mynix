{ ... }:
# WireGuard link to liver (machines/liver/wireguard.nix). kago is behind
# Starlink CGNAT, so it dials out and keeps the tunnel open with keepalives.
# Private key generated here on first start; it never leaves kago.
{
  networking.wireguard.interfaces.wg0 = {
    ips = [ "10.100.0.2/24" ];
    privateKeyFile = "/var/lib/wireguard/wg0.key";
    generatePrivateKeyFile = true;
    peers = [ ];
  };
}
