{ ... }:
# liver is the mesh's public host (modules/networking/wg-mesh.nix) and runs
# the wpex relay; the others reach it, and each other when away from home,
# through that. Its old wg0 hub (10.100.0.0/24) was retired once kago's
# backups and signi's immich ML moved onto the mesh.
{
  mynix.wgMesh = {
    enable = true;
    relay.enable = true;
  };
}
