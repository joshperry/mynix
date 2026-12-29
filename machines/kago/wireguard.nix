{ ... }:
# kago is behind Starlink CGNAT: on the mesh it dials out (to liver through
# wpex) and keeps its mappings open with keepalives; at home it reaches the
# other hosts directly over the LAN.
{
  mynix.wgMesh.enable = true;
}
