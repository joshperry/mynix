{ ... }:
# kago is behind Starlink CGNAT: on the mesh it dials out (to liver through
# wpex) and keeps its mappings open with keepalives; at home it reaches the
# other hosts directly over the LAN.
{
  mynix.wgMesh.enable = true;
  # Pilot for wg-meshd (2026-12-29); kago has no NetworkManager, so netlink
  # is what starts its rechecks.
  mynix.wgMesh.watcher = "go";
}
