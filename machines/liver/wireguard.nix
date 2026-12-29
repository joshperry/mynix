{ ... }:
# WireGuard hub for liver's private links. kago is behind Starlink CGNAT, so
# it dials in here and keeps the tunnel open; nothing reaches kago otherwise.
#   10.100.0.1  liver
#   10.100.0.2  kago
#   10.100.0.3  signi (TEMP: immich ML on its GPU, machines/signi/immich-ml.nix)
# Private keys are generated on each host on first start and never leave it.
{
  networking.wireguard.interfaces.wg0 = {
    ips = [ "10.100.0.1/24" ];
    listenPort = 51820;
    privateKeyFile = "/var/lib/wireguard/wg0.key";
    generatePrivateKeyFile = true;
    # Public key, readable without root, for configuring the other side.
    postSetup = "wg show wg0 public-key > /var/lib/wireguard/wg0.pub";
    peers = [
      {
        name = "kago";
        publicKey = "Bv+6FIoSdaP2+uEW19z8G44Z5VNWV0whWIdZCh4BaEk=";
        allowedIPs = [ "10.100.0.2/32" ];
      }
      # TEMP: drop with machines/signi/immich-ml.nix after the bulk import.
      {
        name = "signi";
        publicKey = "6eQ2RNRb5Kluu56NBkoeLDyYYscO5LG2FA9ho788FTM=";
        allowedIPs = [ "10.100.0.3/32" ];
      }
    ];
  };

  networking.firewall.allowedUDPPorts = [ 51820 ];

  # The mesh (modules/networking/wg-mesh.nix): liver is its public host and
  # runs the wpex relay. wg0 above stays until kago and signi move over.
  mynix.wgMesh = {
    enable = true;
    relay.enable = true;
  };
}
