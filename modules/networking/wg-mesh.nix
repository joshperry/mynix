{ config, lib, pkgs, ... }:

# WireGuard mesh: kernel WireGuard between every pair of hosts, direct over the
# LAN when both are home, otherwise through a wpex relay on liver.
#
# wpex (packages/tools/wpex.nix) forwards stock WireGuard by session index and
# never decrypts, so relayed traffic stays end-to-end encrypted between the
# two hosts; liver only sees ciphertext. Every peer is a /32 on every host:
# falling back changes a peer's *endpoint*, never the routing.
#
# Peers without a static public endpoint start on the relay (it always
# resolves, wherever the host is). wg-mesh-watch then, per peer:
#   - on the relay and the peer's LAN name resolves and pings: try the LAN
#     endpoint; failed attempts back off (probeEvery doubling, up to 1h);
#   - on the LAN and nothing received for staleAfter seconds: back to the
#     relay.
# Switching removes and re-adds the peer, which drops the session and forces
# a fresh handshake over the new path (wpex can only route a session whose
# handshake it saw). WireGuard's own roaming then moves the other side's
# endpoint to wherever authenticated packets arrive from.
#
# Every peer keeps alive every 25s: it keeps NAT mappings and wpex's session
# table fresh, and means a working path receives something at least every
# 25s, so a receive counter that stops moving means "path is dead", not
# "idle". (The handshake time is too coarse: it only renews every 2 minutes.)
#
# The LAN names (*.lan) are served by mino's DNS, so they only resolve at
# home; away from home a host doesn't even probe.
#
# Enrolling a host: enable it, switch, then copy <stateDir>/mesh0.pub into
# its entry in wg-mesh-hosts.nix. Hosts with publicKey = null are left out
# everywhere (peers and the relay allowlist).
let
  cfg = config.mynix.wgMesh;
  inherit (lib) mkOption mkEnableOption mkIf types;

  self = cfg.hosts.${cfg.self};
  enrolled = lib.filterAttrs (_: h: h.publicKey != null) cfg.hosts;
  others = lib.filterAttrs (n: _: n != cfg.self) enrolled;

  relayEndpoint = "${cfg.relay.host}:${toString cfg.relay.port}";
  isPublic = h: h.endpoint != null;
  # Switchable: both at the same site and the peer has a LAN endpoint.
  switchable = h: !(isPublic h) && h.lanEndpoint != null
    && self.site != null && h.site == self.site;

  peerFor = name: h: {
    inherit name;
    inherit (h) publicKey;
    allowedIPs = [ "${h.ip}/32" ];
    # A public host waits for the others to dial in (they keep alive to it).
    endpoint =
      if isPublic h then h.endpoint
      else if isPublic self then null
      else relayEndpoint;
    persistentKeepalive = if isPublic self && !(isPublic h) then null else 25;
  };

  watched = lib.filterAttrs (_: switchable) others;

  watch = pkgs.writeShellApplication {
    name = "wg-mesh-watch";
    runtimeInputs = with pkgs; [ wireguard-tools iputils gawk getent coreutils util-linux ];
    text = ''
      IF=${cfg.interface}
      RELAY_HOST=${cfg.relay.host}
      RELAY_PORT=${toString cfg.relay.port}
      STALE=${toString cfg.watch.staleAfter}
      SETTLE=${toString cfg.watch.settle}
      PROBE=${toString cfg.watch.probeEvery}
      STATE=/run/wg-mesh
      # WG_MESH_RECHECK=1 (wg-mesh-recheck, on network changes): skip the
      # settle/backoff waits and test LAN paths right now.
      RECHECK=''${WG_MESH_RECHECK:-0}
      mkdir -p "$STATE"
      # The timer and recheck units can overlap; one at a time.
      exec 9>"$STATE/lock"
      flock 9
      now=$(date +%s)

      relay_ips=$(getent ahosts "$RELAY_HOST" | awk '{print $1}' | sort -u || true)

      # wg prints v4:port or [v6]:port
      ep_ip()   { local e=$1; e=''${e%:*}; e=''${e#[}; echo "''${e%]}"; }
      ep_port() { echo "''${1##*:}"; }

      set_peer() { # name pubkey ip endpoint
        wg set "$IF" peer "$2" remove
        wg set "$IF" peer "$2" allowed-ips "$3/32" endpoint "$4" persistent-keepalive 25
        echo "$now" > "$STATE/$1.switched"
        echo 0 > "$STATE/$1.rx"
        echo "$now" > "$STATE/$1.rxchanged"
        echo "$1: endpoint -> $4"
      }

      check() { # name pubkey ip lanhost lanport
        local name=$1 pk=$2 ip=$3 lanhost=$4 lanport=$5
        local rx lastrx rxchanged ep switched lastprobe backoff tried on_relay=0 alive=0 lanip
        rx=$(wg show "$IF" transfer | awk -v k="$pk" '$1==k{print $2}')
        rx=''${rx:-0}
        ep=$(wg show "$IF" endpoints | awk -v k="$pk" '$1==k{print $2}')
        lastrx=$(cat "$STATE/$name.rx" 2>/dev/null || echo -1)
        rxchanged=$(cat "$STATE/$name.rxchanged" 2>/dev/null || echo 0)
        if [ "$rx" != "$lastrx" ]; then
          echo "$rx" > "$STATE/$name.rx"
          echo "$now" > "$STATE/$name.rxchanged"
          rxchanged=$now
        fi
        switched=$(cat "$STATE/$name.switched" 2>/dev/null || echo 0)
        lastprobe=$(cat "$STATE/$name.probed" 2>/dev/null || echo 0)
        backoff=$(cat "$STATE/$name.backoff" 2>/dev/null || echo "$PROBE")

        if [ -n "$ep" ] && [ "$ep" != "(none)" ] \
           && [ "$(ep_port "$ep")" = "$RELAY_PORT" ] \
           && grep -qxF "$(ep_ip "$ep")" <<<"$relay_ips"; then
          on_relay=1
        fi
        if [ "$rx" -gt 0 ] && [ $((now - rxchanged)) -lt "$STALE" ]; then
          alive=1
        fi

        if [ "$RECHECK" = 1 ]; then
          if [ "$on_relay" = 0 ] && [ -n "$ep" ] && [ "$ep" != "(none)" ]; then
            # On the LAN: is that address still there?
            ping -c2 -W1 "$(ep_ip "$ep")" >/dev/null 2>&1 && return 0
            set_peer "$name" "$pk" "$ip" "$RELAY_HOST:$RELAY_PORT"
          else
            echo "$now" > "$STATE/$name.probed"
            echo "$PROBE" > "$STATE/$name.backoff"
            lanip=$(getent ahostsv4 "$lanhost" | awk 'NR==1{print $1}' || true)
            if [ -n "$lanip" ] && ping -c1 -W1 "$lanip" >/dev/null 2>&1; then
              echo "$now" > "$STATE/$name.tried-lan"
              set_peer "$name" "$pk" "$ip" "$lanip:$lanport"
            fi
          fi
          return 0
        fi

        # Just switched: give the handshake time before judging.
        [ $((now - switched)) -lt "$SETTLE" ] && return 0

        if [ "$on_relay" = 1 ] || [ -z "$ep" ] || [ "$ep" = "(none)" ]; then
          [ "$alive" = 1 ] && [ $((now - lastprobe)) -lt "$backoff" ] && return 0
          echo "$now" > "$STATE/$name.probed"
          lanip=$(getent ahostsv4 "$lanhost" | awk 'NR==1{print $1}' || true)
          if [ -n "$lanip" ] && ping -c1 -W1 "$lanip" >/dev/null 2>&1; then
            echo "$now" > "$STATE/$name.tried-lan"
            set_peer "$name" "$pk" "$ip" "$lanip:$lanport"
          elif [ "$alive" = 0 ]; then
            set_peer "$name" "$pk" "$ip" "$RELAY_HOST:$RELAY_PORT"
          fi
        elif [ "$alive" = 0 ]; then
          # LAN path dead. If we only just tried it, back off further probes.
          tried=$(cat "$STATE/$name.tried-lan" 2>/dev/null || echo 0)
          if [ $((now - tried)) -lt $((SETTLE + STALE)) ]; then
            backoff=$((backoff * 2)); [ "$backoff" -gt 3600 ] && backoff=3600
          else
            backoff=$PROBE
          fi
          echo "$backoff" > "$STATE/$name.backoff"
          set_peer "$name" "$pk" "$ip" "$RELAY_HOST:$RELAY_PORT"
        else
          echo "$PROBE" > "$STATE/$name.backoff"
        fi
      }

      ${lib.concatStrings (lib.mapAttrsToList (name: h:
        let lan = lib.splitString ":" h.lanEndpoint; in ''
          check ${lib.escapeShellArgs [ name h.publicKey h.ip (lib.head lan) (lib.last lan) ]} || echo "${name}: check failed" >&2
        '') watched)}
    '';
  };
in
{
  options.mynix.wgMesh = {
    enable = mkEnableOption "the WireGuard mesh";

    self = mkOption {
      type = types.str;
      default = config.networking.hostName;
      description = "This host's entry in hosts.";
    };

    interface = mkOption { type = types.str; default = "mesh0"; };
    port = mkOption { type = types.port; default = 51821; description = "WireGuard listen port on every host."; };
    prefixLength = mkOption { type = types.int; default = 24; };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/wireguard";
      description = "Where the private key is generated and the public key written. Must persist.";
    };

    relay = {
      enable = mkEnableOption "the wpex relay on this host";
      host = mkOption { type = types.str; default = "6bit.com"; };
      port = mkOption { type = types.port; default = 51822; };
      package = mkOption {
        type = types.package;
        default = pkgs.callPackage ../../packages/tools/wpex.nix { };
      };
      broadcastRate = mkOption {
        type = types.ints.unsigned;
        default = 20;
        description = "Handshake-initiation broadcasts per second (wpex --broadcast-rate).";
      };
    };

    watch = {
      staleAfter = mkOption { type = types.int; default = 60; description = "Seconds with nothing received before a path counts as dead (peers keep alive every 25s)."; };
      settle = mkOption { type = types.int; default = 30; description = "Seconds after a switch before judging it."; };
      probeEvery = mkOption { type = types.int; default = 300; description = "Base interval for trying the LAN while on the relay."; };
    };

    hosts = mkOption {
      description = "Every mesh host.";
      type = types.attrsOf (types.submodule {
        options = {
          ip = mkOption { type = types.str; description = "Mesh address."; };
          publicKey = mkOption { type = types.nullOr types.str; default = null; };
          endpoint = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Static public host:port. Such a host is always dialed directly.";
          };
          site = mkOption { type = types.nullOr types.str; default = null; };
          lanEndpoint = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "host:port on the site LAN, tried when both ends are at the same site.";
          };
        };
      });
    };
  };

  config = lib.mkMerge [
    { mynix.wgMesh.hosts = import ./wg-mesh-hosts.nix; }

    (mkIf cfg.enable {
      assertions = [{
        assertion = cfg.hosts ? ${cfg.self};
        message = "wgMesh: no hosts entry for ${cfg.self}";
      }];

      networking.wireguard.interfaces.${cfg.interface} = {
        ips = [ "${self.ip}/${toString cfg.prefixLength}" ];
        listenPort = cfg.port;
        privateKeyFile = "${cfg.stateDir}/${cfg.interface}.key";
        generatePrivateKeyFile = true;
        postSetup = "wg show ${cfg.interface} public-key > ${cfg.stateDir}/${cfg.interface}.pub";
        peers = lib.mapAttrsToList peerFor others;
      };

      # WireGuard doesn't answer unauthenticated packets, so the port reveals
      # nothing. Services stay closed on the mesh unless a host opens them on
      # networking.firewall.interfaces.<interface>.
      networking.firewall.allowedUDPPorts = [ cfg.port ];

      systemd.services.wg-mesh-watch = mkIf (watched != { }) {
        description = "Move ${cfg.interface} peers between LAN and relay endpoints";
        after = [ "wireguard-${cfg.interface}.service" ];
        requires = [ "wireguard-${cfg.interface}.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe watch;
        };
      };
      systemd.services.wg-mesh-recheck = mkIf (watched != { }) {
        description = "Re-test ${cfg.interface} LAN paths after a network change";
        after = [ "wireguard-${cfg.interface}.service" ];
        requires = [ "wireguard-${cfg.interface}.service" ];
        environment.WG_MESH_RECHECK = "1";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe watch;
        };
      };
      # Roaming hosts: re-test as soon as NetworkManager brings a network up
      # or renews DHCP (also how a resume at a new location shows up),
      # instead of waiting staleAfter for the receive counter to go quiet.
      networking.networkmanager.dispatcherScripts =
        lib.optional (config.networking.networkmanager.enable && watched != { }) {
          type = "basic";
          source = pkgs.writeShellScript "wg-mesh-dispatch" ''
            [ "$1" = "${cfg.interface}" ] && exit 0
            case "$2" in
              up|dhcp4-change|dhcp6-change|connectivity-change)
                ${config.systemd.package}/bin/systemctl start --no-block wg-mesh-recheck.service ;;
            esac
          '';
        };

      systemd.timers.wg-mesh-watch = mkIf (watched != { }) {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "20s";
          OnUnitActiveSec = "15s";
          AccuracySec = "1s";
        };
      };
    })

    (mkIf cfg.relay.enable {
      systemd.services.wpex = {
        description = "WireGuard relay for the mesh (forwards ciphertext by session index)";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        serviceConfig = {
          ExecStart = lib.escapeShellArgs ([
            (lib.getExe cfg.relay.package)
            "--port" (toString cfg.relay.port)
            "--broadcast-rate" (toString cfg.relay.broadcastRate)
          ] ++ lib.concatMap (h: [ "--allow" h.publicKey ]) (lib.attrValues enrolled));
          DynamicUser = true;
          Restart = "on-failure";
          # Plain UDP socket on an unprivileged port; nothing else needed.
          CapabilityBoundingSet = "";
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
          RestrictNamespaces = true;
          SystemCallArchitectures = "native";
          MemoryMax = "64M";
        };
      };
      networking.firewall.allowedUDPPorts = [ cfg.relay.port ];
    })
  ];
}
