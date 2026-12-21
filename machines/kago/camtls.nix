{ pkgs, ... }:
# TEMP: capture the camera's FTPS handshakes (josh's a7C -> vsftpd) to catch
# the next intermittent "certificate" failure; it last failed and then fixed
# itself on 2026-12-21 at 12:50 with no change on kago. Analyze
# /var/lib/camtls/cap.pcap with tshark after the next failure, then delete
# this file. The pcap is world-readable so ada can fetch it without sudo.
{
  systemd.services.camtls-capture = {
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.tcpdump}/bin/tcpdump -i any -nn -U -s 0 -w /var/lib/camtls/cap.pcap tcp port 21";
      StateDirectory = "camtls";
      StateDirectoryMode = "0755";
      UMask = "0022";
    };
  };

  warnings = [ "TEMP: kago camtls-capture (camtls.nix) is running tcpdump on the camera FTP port; remove after the next camera TLS failure is analyzed" ];
}
