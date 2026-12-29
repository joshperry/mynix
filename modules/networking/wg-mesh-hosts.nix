# The mesh's host table (modules/networking/wg-mesh.nix). 10.101.0.0/24 so it
# can run beside liver's wg0 hub (10.100.0.0/24) until that moves over; the
# last octet matches wg0 where a host has one.
#
# publicKey: add once the host has enabled the mesh and its
# <stateDir>/mesh0.pub has been copied here.
#
# No LAN addresses: hosts find each other on a shared link by mDNS. Only a
# host with a static public endpoint (liver) lists one.
{
  liver = {
    ip = "10.101.0.1";
    endpoint = "6bit.com:51821";
  };
  kago = {
    ip = "10.101.0.2";
  };
  signi = {
    ip = "10.101.0.3";
  };
  mino = {
    ip = "10.101.0.4";
  };
  mantissa = {
    ip = "10.101.0.5";
  };
}
