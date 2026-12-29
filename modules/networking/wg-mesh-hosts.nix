# The mesh's host table (modules/networking/wg-mesh.nix). 10.101.0.0/24 so it
# can run beside liver's wg0 hub (10.100.0.0/24) until that moves over; the
# last octet matches wg0 where a host has one.
#
# publicKey: add once the host has enabled the mesh and its
# <stateDir>/mesh0.pub has been copied here.
#
# No LAN addresses: hosts find each other on a shared link by mDNS. Only a
# host with a static public endpoint (liver) lists one.
#
# Each attribute name is also the host's mesh name: <name>.mesh.internal.
{
  liver = {
    ip = "10.101.0.1";
    endpoint = "6bit.com:51821";
    relay = true;  # runs wpex; every other host reaches liver through it
    publicKey = "xO2VjfiYp7ZoXjpyu2bGsqOcCqBfnKieKx8KOZoZYxo=";
  };
  kago = {
    ip = "10.101.0.2";
    publicKey = "xRs6DGA+ZrYiRVdxjxCVoVCW5Gsk4+utybZ9kGMK9xE=";
  };
  signi = {
    ip = "10.101.0.3";
    publicKey = "OLuivK7/qmP6PtRDsETVdl/1Py5Z0s36lfR+R9E47Qw=";
  };
  mino = {
    ip = "10.101.0.4";
  };
  mantissa = {
    ip = "10.101.0.5";
    publicKey = "cmGLzE19+Q9bo2pv+DBwA5JufA9E44I69dmzkVOHA0I=";
  };
}
