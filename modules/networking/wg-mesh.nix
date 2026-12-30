{ config, lib, pkgs, ... }:

# WireGuard mesh: kernel WireGuard between every pair of hosts, direct over the
# LAN when both are home, otherwise through a wpex relay on liver.
#
# wpex (packages/tools/wpex.nix) forwards stock WireGuard by session index and
# never decrypts, so relayed traffic stays end-to-end encrypted between the
# two hosts; liver only sees ciphertext. Every peer is a /32 on every host:
# falling back changes a peer's *endpoint*, never the routing.
#
# LAN discovery is mDNS: every non-public host advertises _wgmesh._udp on
# its WireGuard port with its public key in the TXT record. A peer found
# advertising its key on one of our links (and answering a ping, since
# avahi's cache can outlive a departed host by ~2 minutes) is a LAN
# candidate. mDNS isn't authenticated; it only chooses which address to
# try, and the WireGuard handshake does the authenticating.
#
# Peers without a static public endpoint start with none: nix sets only
# their key and address, so their units need no DNS (at boot one that ran
# before the network failed and stayed failed). The watcher picks the path:
# the LAN if the peer is found on a link, otherwise the relay (it always
# resolves, wherever the host is). Then, per peer:
#   - wg-mesh-mdns: a mesh service appearing on a link (a host arriving, or
#     us arriving somewhere) starts wg-mesh-recheck at once;
#   - wg-mesh-recheck (also started by NetworkManager on network changes):
#     relayed peers found on a link are promoted; LAN peers whose address no
#     longer answers go back to the relay;
#   - wg-mesh-watch (15s timer, the backstop): on the LAN and nothing
#     received for staleAfter seconds -> relay; on the relay -> look again
#     every probeEvery (doubling after failed LAN attempts, up to 1h).
# Switching removes and re-adds the peer, which drops the session and forces
# a fresh handshake over the new path (wpex can only route a session whose
# handshake it saw). WireGuard's own roaming then moves the other side's
# endpoint to wherever authenticated packets arrive from.
#
# Every peer keeps alive every 25s: it keeps NAT mappings and wpex's session
# table fresh. But WireGuard restarts a peer's keepalive timer on packets
# received as well as sent, so between two idle hosts only one ends up
# sending: the other's receive counter moves, its own can stand still on a
# working path (kago and mantissa flapped LAN<->relay every ~2 minutes on
# exactly this). So a LAN receive counter quiet for staleAfter is only a
# suspicion: the watcher pings the peer's mesh address through the tunnel,
# and only a missing reply means "path is dead". (The handshake time is too
# coarse: it only renews every 2 minutes.)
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
  # Any two non-public hosts may meet on a LAN.
  switchable = h: !(isPublic self) && !(isPublic h);

  # wpex can only hand a handshake to a host whose address it has seen in
  # a handshake through it. So every host reaches the relay host *through*
  # wpex (and the relay host reaches everyone through its own wpex, over
  # loopback): each host always has a live session via wpex, and when one
  # side of a pair moves to the relay, wpex can reach the other at once.
  # Without this a host that stays put (signi at home, mantissa leaving)
  # only followed after its own staleAfter timer: ~70s.
  peerFor = name: h: {
    inherit name;
    inherit (h) publicKey;
    allowedIPs = [ "${h.ip}/32" ];
    endpoint =
      if self.relay then "127.0.0.1:${toString cfg.relay.port}"
      else if h.relay then relayEndpoint
      else if isPublic h then h.endpoint
      # A public host waits for the others to dial in; between two
      # non-public hosts the watcher sets the endpoint (LAN or relay).
      else null;
    persistentKeepalive =
      if isPublic self && !self.relay && !(isPublic h) then null else 25;
  } // lib.optionalAttrs (!self.relay && isPublic h) {
    # wg-mesh-watch re-sets only the switchable peers; a public one is set
    # by its own unit alone, once. Booted before DNS worked (mantissa before
    # Wi-Fi), wg gave up at once ("Name or service not known", despite
    # WG_ENDPOINT_RESOLUTION_RETRIES=infinity) and the peer stayed missing
    # until the next switch. Refresh mode restarts until the name resolves.
    dynamicEndpointRefreshSeconds = 300;
    dynamicEndpointRefreshRestartSeconds = 5;
  };

  watched = lib.filterAttrs (_: switchable) others;
  # networking.wireguard sets each peer in its own unit, after
  # network-online.target; a restart removes and re-adds the peer without
  # an endpoint, and the watcher sets one again.
  peerUnits = map (n: "wireguard-${cfg.interface}-peer-${n}.service") (lib.attrNames watched);
  serviceType = "_wgmesh._udp";
  advertise = !(isPublic self) && self.publicKey != null;

  # Two implementations of the same watcher (watcher option): the bash one
  # below, run by a timer, a recheck unit, an avahi-browse listener and a
  # NetworkManager hook; or wg-meshd, one Go daemon doing the same over
  # wgctrl, avahi's D-Bus API and netlink. tests/wg-mesh.nix runs both.
  bashWatch = watched != { } && cfg.watcher == "bash";
  goWatch = watched != { } && cfg.watcher == "go";
  # wg-mesh-recheck [--wait], whichever runs.
  recheck = if cfg.watcher == "go" then cfg.watcherPackage else kick;
  # Called by the peer units through the system profile, not the store
  # path: updating the watcher then leaves the peer units alone, instead of
  # restarting them (and dropping every session) on each update. The
  # profile is switched before units start, at boot and on a switch.
  recheckExe = "/run/current-system/sw/bin/wg-mesh-recheck";
  meshdConfig = pkgs.writeText "wg-meshd.json" (builtins.toJSON {
    inherit (cfg) interface;
    inherit serviceType;
    relayHost = cfg.relay.host;
    relayPort = cfg.relay.port;
    stateDir = "/run/wg-mesh";
    inherit (cfg.watch) staleAfter settle probeEvery;
    interval = 15;
    peers = lib.mapAttrsToList (name: h: { inherit name; inherit (h) publicKey ip; }) watched;
  });

  # Request a recheck: flag it, then start the unit (--wait: until done).
  kick = pkgs.writeShellScriptBin "wg-mesh-recheck" ''
    mkdir -p /run/wg-mesh
    touch /run/wg-mesh/pending
    if [ "''${1:-}" = --wait ]; then
      exec ${config.systemd.package}/bin/systemctl start wg-mesh-recheck.service
    fi
    exec ${config.systemd.package}/bin/systemctl start --no-block wg-mesh-recheck.service
  '';

  watch = pkgs.writeShellApplication {
    name = "wg-mesh-watch";
    runtimeInputs = with pkgs; [ wireguard-tools iputils gawk getent coreutils util-linux avahi ];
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

      # The relay as a literal address. A freshly joined network often has
      # no DNS yet when NetworkManager fires, so remember the last answer
      # (liver's address is static; /run survives suspend). IPv4 first: new
      # networks are likelier to have broken IPv6 than broken IPv4.
      RELAY_CACHE="$STATE/relay-addr"
      # Once per pass (a recheck can run several), so a pass never acts on
      # an answer from before the network changed.
      resolve_relay() {
        relay_ip=$( { getent ahostsv4 "$RELAY_HOST"; getent ahosts "$RELAY_HOST"; } 2>/dev/null \
          | awk 'NR==1{print $1}' || true)
        if [ -n "$relay_ip" ]; then
          echo "$relay_ip" > "$RELAY_CACHE"
        else
          relay_ip=$(cat "$RELAY_CACHE" 2>/dev/null || true)
        fi
        relay_ips=$( { getent ahosts "$RELAY_HOST" 2>/dev/null | awk '{print $1}'; echo "$relay_ip"; } | sort -u || true)
      }
      relay_endpoint() {
        [ -n "$relay_ip" ] || return 1
        case "$relay_ip" in
          *:*) echo "[$relay_ip]:$RELAY_PORT" ;;
          *)   echo "$relay_ip:$RELAY_PORT" ;;
        esac
      }

      # wg prints v4:port or [v6]:port
      ep_ip()   { local e=$1; e=''${e%:*}; e=''${e#[}; echo "''${e%]}"; }
      ep_port() { echo "''${1##*:}"; }

      # Endpoint of a peer advertising this key on one of our links, if it
      # also answers a ping. avahi's protocol column is the family the
      # service was seen on, not the family of the resolved address, so pick
      # by the address: IPv4 first, else a global IPv6 (link-local would
      # need a %scope).
      mdns_cache=""
      lan_addr() { # pubkey
        local addr
        if [ -z "$mdns_cache" ]; then
          # Bounded: started while a link is going away, avahi-browse can
          # wait on a resolve that never finishes (mantissa: over 2 minutes,
          # holding the lock, so every timer pass queued behind it). It
          # answers from avahi's cache, normally in milliseconds.
          mdns_cache=$(timeout 5 avahi-browse -rpt ${serviceType} 2>/dev/null || true)
          mdns_cache=''${mdns_cache:-none}
        fi
        local host port v4
        # The advertising host's name and port (first match).
        read -r host port < <(awk -F';' -v k="\"key=$1\"" -v skip="$IF" '
          $1=="=" && $2!=skip && index($10, k) { print $7, $9; exit }' <<<"$mdns_cache") || true
        [ -n "''${host:-}" ] || return 0
        # IPv4 asked for explicitly: what avahi-browse resolved is often a
        # temporary (privacy) IPv6 address, which rotates.
        v4=$(timeout 3 avahi-resolve -4 -n "$host" 2>/dev/null | awk 'NR==1{print $2}' || true)
        if [ -n "$v4" ]; then
          addr="$v4:$port"
        else
          addr=$(awk -F';' -v k="\"key=$1\"" -v skip="$IF" '
            $1=="=" && $2!=skip && index($10, k) && $8 ~ /:/ && $8 !~ /^fe80/ { print "[" $8 "]:" $9; exit }' \
            <<<"$mdns_cache")
        fi
        [ -n "$addr" ] && ping -c1 -W1 "$(ep_ip "$addr")" >/dev/null 2>&1 && echo "$addr"
        return 0
      }

      # endpoint is always a literal address (resolved beforehand), so the
      # re-add can't fail on DNS after the remove has dropped the peer.
      set_peer() { # name pubkey ip endpoint
        wg set "$IF" peer "$2" remove || return 1
        if ! wg set "$IF" peer "$2" allowed-ips "$3/32" endpoint "$4" persistent-keepalive 25; then
          echo "$1: could not set endpoint $4" >&2
          return 1
        fi
        echo "$now" > "$STATE/$1.switched"
        echo 0 > "$STATE/$1.rx"
        echo "$now" > "$STATE/$1.rxchanged"
        echo "$1: endpoint -> $4"
      }

      to_relay() { # name pubkey ip
        local e
        if ! e=$(relay_endpoint); then
          echo "$1: relay address unknown (no DNS, nothing cached); endpoint unchanged" >&2
          return 0
        fi
        set_peer "$1" "$2" "$3" "$e"
      }

      check() { # name pubkey ip
        local name=$1 pk=$2 ip=$3
        local rx lastrx rxchanged ep switched lastprobe backoff tried on_relay=0 alive=0 lan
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
            to_relay "$name" "$pk" "$ip"
          else
            echo "$now" > "$STATE/$name.probed"
            echo "$PROBE" > "$STATE/$name.backoff"
            lan=$(lan_addr "$pk")
            if [ -n "$lan" ]; then
              echo "$now" > "$STATE/$name.tried-lan"
              set_peer "$name" "$pk" "$ip" "$lan"
            else
              missed=1
            fi
          fi
          return 0
        fi

        # Just switched: give the handshake time before judging.
        [ $((now - switched)) -lt "$SETTLE" ] && return 0

        if [ "$on_relay" = 1 ] || [ -z "$ep" ] || [ "$ep" = "(none)" ]; then
          [ "$alive" = 1 ] && [ $((now - lastprobe)) -lt "$backoff" ] && return 0
          echo "$now" > "$STATE/$name.probed"
          lan=$(lan_addr "$pk")
          if [ -n "$lan" ]; then
            echo "$now" > "$STATE/$name.tried-lan"
            set_peer "$name" "$pk" "$ip" "$lan"
          elif [ "$alive" = 0 ] && [ "$on_relay" = 0 ]; then
            # No endpoint yet. One already on the relay is left alone even
            # when quiet: setting it again only drops the handshake in
            # progress (the peer may be off, or still joining a network),
            # and WireGuard keeps retrying on its own.
            to_relay "$name" "$pk" "$ip"
          fi
        elif [ "$alive" = 0 ] && ping -c2 -W1 "$ip" >/dev/null 2>&1; then
          # Quiet, not dead: only one side of a pair sends keepalives (see
          # the top), and the reply moved our receive counter.
          return 0
        elif [ "$alive" = 0 ]; then
          # LAN path dead. If we only just tried it, back off further probes.
          tried=$(cat "$STATE/$name.tried-lan" 2>/dev/null || echo 0)
          if [ $((now - tried)) -lt $((SETTLE + STALE)) ]; then
            backoff=$((backoff * 2)); [ "$backoff" -gt 3600 ] && backoff=3600
          else
            backoff=$PROBE
          fi
          echo "$backoff" > "$STATE/$name.backoff"
          to_relay "$name" "$pk" "$ip"
        else
          echo "$PROBE" > "$STATE/$name.backoff"
        fi
      }

      run_all() {
        now=$(date +%s)
        mdns_cache=""
        resolve_relay
        ${lib.concatStrings (lib.mapAttrsToList (name: h: ''
          check ${lib.escapeShellArgs [ name h.publicKey h.ip ]} || echo "${name}: check failed" >&2
        '') watched)}
      }

      if [ "$RECHECK" = 1 ]; then
        # A request that arrived while we ran (systemctl start joins a
        # running job instead of queueing another) left a fresh flag: go
        # again, so a network change is never judged by a pass that began
        # before it.
        # Right after joining a network avahi hasn't discovered anyone yet:
        # if a relayed peer wasn't found on a link, look again a few times
        # over ~10s before leaving it to mDNS events and the timer.
        tries=0
        while :; do
          rm -f "$STATE/pending"
          missed=0
          run_all
          [ -e "$STATE/pending" ] && continue
          if [ "$missed" = 1 ] && [ "$tries" -lt 3 ]; then
            tries=$((tries + 1))
            sleep 3
            continue
          fi
          break
        done
      else
        run_all
      fi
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
    domain = mkOption {
      type = types.str;
      default = "mesh.internal";
      description = ''
        Mesh hosts are named <host>.<domain> in /etc/hosts, generated from
        the host table. .internal is ICANN's reserved private-use TLD.
      '';
    };
    port = mkOption { type = types.port; default = 51821; description = "WireGuard listen port on every host."; };
    prefixLength = mkOption { type = types.int; default = 24; };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/wireguard";
      description = "Where the private key is generated and the public key written. Must persist.";
    };

    relay = {
      enable = mkOption {
        type = types.bool;
        # Hosts outside the table (or with the mesh off) never run it; and
        # this is read even when the mesh is off, so don't index the table.
        default = cfg.enable && ((cfg.hosts.${cfg.self} or { }).relay or false);
        defaultText = lib.literalExpression "config.mynix.wgMesh.hosts.<self>.relay";
        description = "Run the wpex relay on this host.";
      };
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

    watcher = mkOption {
      type = types.enum [ "bash" "go" ];
      default = "bash";
      description = ''
        Which watcher moves peers between LAN and relay: the bash scripts in
        this module, or wg-meshd (Go). Same behaviour; tests/wg-mesh.nix
        checks both.
      '';
    };
    watcherPackage = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../packages/tools/wg-meshd.nix { };
      description = "wg-meshd, for watcher = \"go\".";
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
          relay = mkOption {
            type = types.bool;
            default = false;
            description = "This host runs the wpex relay (at relay.host:relay.port).";
          };
          endpoint = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Static public host:port. Such a host is always dialed directly.";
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

      # Names from the same reviewed table as the keys: no resolver to be
      # down, and they can't drift from the peers. Every enrolled host, and
      # this one even before its key is in.
      networking.hosts = lib.mapAttrs' (n: h: lib.nameValuePair h.ip [ "${n}.${cfg.domain}" ])
        (lib.filterAttrs (n: h: h.publicKey != null || n == cfg.self) cfg.hosts);

      # WireGuard doesn't answer unauthenticated packets, so the port reveals
      # nothing. Services stay closed on the mesh unless a host opens them on
      # networking.firewall.interfaces.<interface>.
      networking.firewall.allowedUDPPorts = [ cfg.port ];

      systemd.services.wg-mesh-watch = mkIf bashWatch {
        description = "Move ${cfg.interface} peers between LAN and relay endpoints";
        after = [ "wireguard-${cfg.interface}.service" ] ++ peerUnits;
        requires = [ "wireguard-${cfg.interface}.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe watch;
        };
      };
      systemd.services.wg-mesh-recheck = mkIf bashWatch {
        description = "Re-test ${cfg.interface} LAN paths after a network change";
        after = [ "wireguard-${cfg.interface}.service" ] ++ peerUnits;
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
        lib.optional (config.networking.networkmanager.enable && bashWatch) {
          type = "basic";
          source = pkgs.writeShellScript "wg-mesh-dispatch" ''
            [ "$1" = "${cfg.interface}" ] && exit 0
            case "$2" in
              up|dhcp4-change|dhcp6-change|connectivity-change)
                ${lib.getExe kick} ;;
            esac
          '';
        };

      # Advertise this host on its links, and watch for others arriving.
      services.avahi = mkIf (advertise || watched != { }) {
        enable = true;
        settings = {
          publish.disable-publishing = false;
          # SRV targets resolve to the host's address records.
          publish.publish-addresses = true;
          # avahi skips point-to-point links anyway; discovery over the mesh
          # itself would be circular.
          server.deny-interfaces = [ cfg.interface ];
        };
        extraServiceFiles.wgmesh = mkIf advertise ''
          <?xml version="1.0" standalone='no'?>
          <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
          <service-group>
            <name replace-wildcards="yes">%h wgmesh</name>
            <service>
              <type>${serviceType}</type>
              <port>${toString cfg.port}</port>
              <txt-record>key=${self.publicKey}</txt-record>
              <txt-record>ip=${self.ip}</txt-record>
            </service>
          </service-group>
        '';
      };

      environment.systemPackages = lib.optional (watched != { }) recheck;

      systemd.services.wg-mesh-mdns = mkIf bashWatch {
        description = "Re-test ${cfg.interface} LAN paths when a mesh host appears on a link";
        wantedBy = [ "multi-user.target" ];
        after = [ "avahi-daemon.service" "wireguard-${cfg.interface}.service" ] ++ peerUnits;
        requires = [ "avahi-daemon.service" ];
        path = [ pkgs.avahi config.systemd.package ];
        # -l: ignore our own advertisement. "+" lines are new services; a
        # departure ("-") can lag a vanished host by minutes, so demotion is
        # left to the receive counter and NetworkManager.
        script = ''
          avahi-browse -pl ${serviceType} | while IFS= read -r line; do
            case "$line" in
              +*) ${lib.getExe kick} ;;
            esac
          done
        '';
        serviceConfig.Restart = "always";
        serviceConfig.RestartSec = 5;
      };

      systemd.timers.wg-mesh-watch = mkIf bashWatch {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "20s";
          OnUnitActiveSec = "15s";
          AccuracySec = "1s";
        };
      };

      # The Go watcher: one daemon for all of the above. avahi still
      # publishes our service (above); wg-meshd browses through it over
      # D-Bus and follows network changes over netlink, so it needs no
      # NetworkManager hook.
      systemd.services.wg-meshd = mkIf goWatch {
        description = "Move ${cfg.interface} peers between LAN and relay endpoints";
        wantedBy = [ "multi-user.target" ];
        after = [ "wireguard-${cfg.interface}.service" "avahi-daemon.service" ] ++ peerUnits;
        requires = [ "wireguard-${cfg.interface}.service" ];
        wants = [ "avahi-daemon.service" ];
        serviceConfig = {
          ExecStart = "${lib.getExe cfg.watcherPackage} run --config ${meshdConfig}";
          Restart = "always";
          RestartSec = 5;
          # The relay's cached address survives a restart.
          RuntimeDirectory = "wg-mesh";
          RuntimeDirectoryPreserve = true;
          # WireGuard over netlink, and raw ICMP.
          CapabilityBoundingSet = [ "CAP_NET_ADMIN" "CAP_NET_RAW" ];
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          RestrictAddressFamilies = [ "AF_UNIX" "AF_NETLINK" "AF_INET" "AF_INET6" ];
          RestrictNamespaces = true;
          SystemCallArchitectures = "native";
        };
      };
    })

    # A peer unit (re)starting -- at boot, or on a switch that changed it --
    # leaves the peer without an endpoint: look for it on the LAN right
    # away (the watch timer puts it on the relay otherwise).
    (mkIf (cfg.enable && watched != { }) {
      systemd.services = lib.mapAttrs' (n: _: lib.nameValuePair "wireguard-${cfg.interface}-peer-${n}" {
        serviceConfig.ExecStartPost = recheckExe;
      }) watched;
    })

    # Without an allowlist wpex relays for anyone (an open amplifier), so it
    # only runs once at least one host is enrolled.
    (mkIf (cfg.relay.enable && enrolled == { }) {
      warnings = [ "wgMesh: relay not started until a host in wg-mesh-hosts.nix has a publicKey" ];
    })

    (mkIf (cfg.relay.enable && enrolled != { }) {
      # The allowlist is a file, not flags: enrolling a host changes only the
      # file, and the switch reloads wpex (SIGHUP) instead of restarting it.
      # A restart empties wpex's session table, so every relayed session
      # has to handshake again and a host that isn't initiating stays
      # unreachable through the relay until it does (kago: ~2 minutes).
      environment.etc."wpex/allow".text = lib.concatStrings (lib.mapAttrsToList
        (n: h: "# ${n}\n${h.publicKey}\n") enrolled);

      systemd.services.wpex = {
        description = "WireGuard relay for the mesh (forwards ciphertext by session index)";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        reloadTriggers = [ config.environment.etc."wpex/allow".source ];
        serviceConfig = {
          ExecStart = lib.escapeShellArgs [
            (lib.getExe cfg.relay.package)
            "--port" (toString cfg.relay.port)
            "--broadcast-rate" (toString cfg.relay.broadcastRate)
            "--allow-file" "/etc/wpex/allow"
          ];
          ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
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
