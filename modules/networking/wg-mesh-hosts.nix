# The mesh's host table (modules/networking/wg-mesh.nix). 10.101.0.0/24 so it
# can run beside liver's wg0 hub (10.100.0.0/24) until that moves over; the
# last octet matches wg0 where a host has one.
#
# publicKey: add once the host has enabled the mesh and its
# <stateDir>/mesh0.pub has been copied here.
{
  liver = {
    ip = "10.101.0.1";
    endpoint = "6bit.com:51821";
  };
  kago = {
    ip = "10.101.0.2";
    site = "home";
    lanEndpoint = "kago.lan:51821";
  };
  signi = {
    ip = "10.101.0.3";
    site = "home";
    lanEndpoint = "signi.lan:51821";
  };
  mino = {
    ip = "10.101.0.4";
    site = "home";
    lanEndpoint = "mino.lan:51821";
  };
  mantissa = {
    ip = "10.101.0.5";
    site = "home";
    lanEndpoint = "mantissa.lan:51821";
  };
}
