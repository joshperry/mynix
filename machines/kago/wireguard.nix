{ ... }:
# WireGuard link to liver (machines/liver/wireguard.nix). kago is behind
# Starlink CGNAT, so it dials out and keeps the tunnel open with keepalives.
# Private key generated here on first start; it never leaves kago.
{
  networking.wireguard.interfaces.wg0 = {
    ips = [ "10.100.0.2/24" ];
    privateKeyFile = "/var/lib/wireguard/wg0.key";
    generatePrivateKeyFile = true;
    # Public key, readable without root, for configuring the other side.
    postSetup = "wg show wg0 public-key > /var/lib/wireguard/wg0.pub";
    peers = [
      {
        name = "liver";
        publicKey = "jk3916leD4HRLbdGcQBQLePNP0ytHKsLr/r2JqnGL1g=";
        allowedIPs = [ "10.100.0.1/32" ];
        endpoint = "6bit.com:51820";
        # Re-resolve if the first lookup at boot fails or liver's address
        # changes.
        dynamicEndpointRefreshSeconds = 300;
        # Hold the CGNAT mapping open so liver can always reach back.
        persistentKeepalive = 25;
      }
    ];
  };

  # The mesh (modules/networking/wg-mesh.nix). wg0 above stays until the
  # liver backups move onto it.
  mynix.wgMesh.enable = true;
}
