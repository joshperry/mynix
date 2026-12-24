{ config, options, pkgs, lib, osConfig, immich-go, ... }:
let
  # SteamVR's vrclient.so is a prebuilt binary that can't find its libs outside
  # the steam FHS env; point its rpath at the env's /usr/lib64 (what fixxr.sh
  # did by hand). Steam replaces the file on every SteamVR update, so a path
  # unit re-runs this whenever SteamVR's app manifest (appid 250820) changes.
  steamvrFixRpath = pkgs.writeShellScript "steamvr-fix-rpath" ''
    set -eu
    steamapps="$HOME/.local/share/Steam/steamapps"
    vrclient="$steamapps/common/SteamVR/bin/linux64/vrclient.so"
    rpath="${osConfig.programs.steam.package.fhsenv}/usr/lib64"

    # The manifest is rewritten repeatedly while an update downloads; only
    # patch when StateFlags (a bitmask) is fully installed (4), ignoring
    # update-waiting (2) and running (64): an update sits at 6 for days with
    # its files staged in steamapps/temp, and common/ is complete meanwhile.
    flags=$(${pkgs.gnused}/bin/sed -n 's/.*"StateFlags"[[:space:]]*"\([0-9]*\)".*/\1/p' \
      "$steamapps/appmanifest_250820.acf" 2>/dev/null || true)
    if [ $(( ''${flags:-0} & ~(2|64) )) -ne 4 ]; then
      echo "SteamVR StateFlags ''${flags:-missing}, not installed or mid-update; skipping"
      exit 0
    fi
    [ -e "$vrclient" ] || { echo "no $vrclient"; exit 0; }

    if [ "$(${pkgs.patchelf}/bin/patchelf --print-rpath "$vrclient")" = "$rpath" ]; then
      echo "vrclient.so rpath already set"
    else
      # patchelf truncates and rewrites the file in place, which would crash a
      # running SteamVR (it runs while flag 64 is set); patch a copy and
      # rename it over, so running processes keep the old inode.
      tmp="$vrclient.steamvr-fix-rpath.tmp"
      trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
      ${pkgs.coreutils}/bin/cp --preserve=mode "$vrclient" "$tmp"
      ${pkgs.patchelf}/bin/patchelf --set-rpath "$rpath" "$tmp"
      ${pkgs.coreutils}/bin/mv -f "$tmp" "$vrclient"
      echo "vrclient.so rpath set to $rpath"
    fi
  '';
in
{
  imports = [ ../.. ];

  # User-level secrets, separate from the system's: secrets/users/josh.yaml
  # is encrypted only to the YubiKey GPG key (not signi's age key), and is
  # decrypted by a user service at login into $XDG_RUNTIME_DIR/secrets.d.
  sops = {
    gnupg.home = config.programs.gpg.homedir;
    # Same (patched) gnupg as the running agent.
    gnupg.package = config.programs.gpg.package;
    defaultSopsFile = ../../../../secrets/users/josh.yaml;
    secrets.email-password = { };
    # photos.6bit.com API key, fed to the wrapped immich-go in home.packages.
    secrets.immich-go-api-key = { };
    # sops-install-secrets decrypts a sops file again for every secret in it
    # (its cache check `data == nil || binary == nil` is always true), and
    # each decrypt here is a YubiKey touch. Upstream fix, still open:
    # https://github.com/Mic92/sops-nix/pull/1007 (issue #956). Drop the
    # patch once mynix's sops-nix lock includes it.
    package = options.sops.package.default.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ./sops-install-secrets-decrypt-once.patch ];
    });
  };
  # With a GPG key sops-nix hangs off graphical-session-pre.target, which
  # nothing starts in the NixOS none+i3 session. graphical-session.target is
  # reached (nixos-fake-graphical-session) after DISPLAY is imported, so
  # pinentry can show. If the YubiKey was absent at login:
  # systemctl --user restart sops-nix
  systemd.user.services.sops-nix.Install.WantedBy =
    lib.mkForce [ "graphical-session.target" ];
  # One decrypt (one YubiKey touch) per switch, not two: sops-nix's
  # activation hook restarts this oneshot, and then sd-switch started it a
  # second time because it had gone inactive while graphical-session.target
  # wants it. Staying active after it exits leaves sd-switch nothing to start.
  systemd.user.services.sops-nix.Service.RemainAfterExit = true;
  # TEMP (2026-12-24): a no-op home change so a test switch re-runs josh's
  # home-manager activation (and sops-nix). Remove after the touch test.
  home.file.".cache/yk-touch-test".text = "2\n";

  # git send-email via liver's submission port (STARTTLS required there).
  # The password comes from the sops secret through a credential helper
  # scoped to that server, so it is never in the git config or the store.
  programs.git.settings = {
    sendemail = {
      smtpServer = "mail.6bit.com";
      smtpServerPort = 587;
      smtpEncryption = "tls";
      smtpUser = "josh@6bit.com";
    };
    credential."smtp://mail.6bit.com:587".helper =
      "!f() { test \"$1\" = get || exit 0; echo \"password=$(cat ${config.sops.secrets.email-password.path})\"; }; f";
  };

  home.packages = with pkgs; [
    # Ardour talks to PipeWire through its JACK API. Bake in what pw-jack
    # does (PipeWire's libjack first on the library path) so the binaries and
    # the desktop entry (Exec=ardour9, from PATH) don't load the real libjack.
    (symlinkJoin {
      name = "ardour-pw-jack-${ardour.version}";
      paths = [ ardour ];
      nativeBuildInputs = [ makeWrapper ];
      postBuild = ''
        for f in $out/bin/*; do
          wrapProgram "$f" --prefix LD_LIBRARY_PATH : ${pipewire.jack}/lib
        done
      '';
    })

    # immich-go (nuketownada fork, flake input) with the photos.6bit.com API
    # key from sops, so it is never on the command line (visible to every
    # user in ps). The key is read at run time, not baked into the store; an
    # explicit --api-key or an already-set variable still wins.
    (symlinkJoin {
      name = "immich-go-sops-${immich-go.version}";
      paths = [ immich-go ];
      nativeBuildInputs = [ makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/immich-go --run '
          key=${config.sops.secrets.immich-go-api-key.path}
          if [ -r "$key" ]; then
            : "''${IMMICH_GO_UPLOAD_API_KEY:=$(<"$key")}"
            : "''${IMMICH_GO_STACK_API_KEY:=$(<"$key")}"
            export IMMICH_GO_UPLOAD_API_KEY IMMICH_GO_STACK_API_KEY
          fi
        '
      '';
    })

    # LAN CA: issue/sign certs against the YubiKey-PIV CA. step-cli/-kms-plugin
    # for ad-hoc cert inspection; yubico-piv-tool to manage the PIV applet.
    mynix.lan-ca
    step-cli
    step-kms-plugin
    yubico-piv-tool
  ];

  # The YubiKey serves both GnuPG (sops-age, OpenPGP applet) and the LAN CA
  # (lan-ca, PIV applet). By default scdaemon grabs the card's CCID interface
  # exclusively, locking out step-kms-plugin's PIV/pcsc access. Route GnuPG
  # through pcscd in shared mode so both applets are usable concurrently.
  # signi-only: requires pcscd, which is enabled system-wide here but not on
  # josh's other hosts that share users/josh/cli.nix.
  #
  # disable-application piv: once the LAN CA was provisioned into PIV slot 9c,
  # scdaemon began auto-selecting the now-populated PIV app and shadowing the
  # OpenPGP app, which broke gpg/ssh signing ("added app 'piv'..." then
  # "smartcard signing failed: General error"). Tell scdaemon to ignore PIV so
  # it always uses OpenPGP. The CA is unaffected: lan-cert/step-kms-plugin reach
  # PIV directly over PCSC/PKCS#11 (libykcs11), never through scdaemon.
  programs.gpg.scdaemonSettings = {
    disable-ccid = true;
    pcsc-shared = true;
    disable-application = "piv";
  };

  # Patched gnupg for THIS agent only (no pkgs.gnupg overlay, so gnupg's many
  # dependents — kwallet/fwupd/flatpak/notmuch/... — are not force-rebuilt).
  # gpg-agent's agent_card_pksign hands the data-to-sign to scdaemon on a single
  # Assuan line and rejects input over ~476 bytes with GPG_ERR_GENERAL, unlike
  # agent_card_pkdecrypt which chunks via "SETDATA --append". That blocks YubiKey
  # SSH auth (Ed25519 OpenPGP key) to venus.lan: OpenSSH host-bound auth embeds
  # venus's CA-signed host cert, inflating the to-be-signed blob to ~681 bytes,
  # and pure EdDSA signs it verbatim — so the card is never even contacted
  # ("smartcard signing failed: General error"). The patch makes pksign chunk
  # SETDATA like pkdecrypt; scdaemon already accumulates --append (MAXLEN 4096)
  # and the T5682 extended-APDU path carries it to the card.
  #
  # Already fixed upstream by gnupg commit fe147645d (NIIBE Yutaka, 2024-12-05,
  # GnuPG-bug-id 7436) via the same prepare_setdata chunking — but only on the
  # 2.5.x dev series. nixpkgs keeps 2.4.x as the default (the 2.4.9->2.5.19 bump
  # PR #435641 was closed) and is adding 2.5 only as an opt-in experimental
  # package (PR #515601, attr gnupg_25_experimental). Drop this patch once that
  # lands, by pointing programs.gpg.package at pkgs.gnupg_25_experimental, or
  # whenever the default gnupg crosses >= 2.5.2.
  programs.gpg.package = pkgs.gnupg.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./gnupg-card-pksign-chunk.patch ];
  });

  # k3s rootless + nix-snapshotter (home-manager user services)
  virtualisation.containerd.rootless = {
    enable = false;
    nixSnapshotterIntegration = true;
  };
  services.nix-snapshotter.rootless.enable = false;
  services.k3s.rootless = {
    enable = false;
    snapshotter = "nix";
    setKubeConfig = true;
    setEmbeddedContainerd = true;
    extraFlags = [
      "--disable traefik"
      "--disable servicelb"
      "--disable metrics-server"
      "--write-kubeconfig-mode 644"
    ];
  };

  # Workaround: upstream k3s-rootless sets EnvironmentFile=null which
  # home-manager's systemd type rejects. Remove it when not set.
  systemd.user.services.k3s.Service.EnvironmentFile = lib.mkForce [];

  # Switch autorandr profile on lid open/close. autorandr's udev hook only
  # fires on display hotplug (autorandr issue #104). logind already reads
  # the lid switch and sends PropertiesChanged for LidClosed (one signal
  # per change, value inline) to any system-bus subscriber, so this needs
  # no root, input group or acpid. --match-edid so it picks docked by
  # EDID instead of falling back to laptop and dropping the Dell.
  systemd.user.services.autorandr-lid = {
    Unit = {
      Description = "Run autorandr when logind reports a lid change";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = toString (pkgs.writeShellScript "autorandr-lid" ''
        ${pkgs.glib.bin}/bin/gdbus monitor --system \
            --dest org.freedesktop.login1 --object-path /org/freedesktop/login1 |
          while IFS= read -r line; do
            case $line in
              *"'LidClosed': <"*)
                echo "$line"
                ${pkgs.autorandr}/bin/autorandr --change --match-edid --default laptop || true
                ;;
            esac
          done
      '');
      Restart = "always";
      RestartSec = 2;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  # Also runs at login, which picks up a steam package change from a switch.
  systemd.user.services.steamvr-fix-rpath = {
    Unit.Description = "Point SteamVR's vrclient.so rpath at the steam FHS env";
    Service = {
      Type = "oneshot";
      ExecStart = "${steamvrFixRpath}";
    };
    Install.WantedBy = [ "default.target" ];
  };
  systemd.user.paths.steamvr-fix-rpath = {
    Unit.Description = "Watch SteamVR's app manifest for updates";
    Path.PathChanged = "%h/.local/share/Steam/steamapps/appmanifest_250820.acf";
    Install.WantedBy = [ "default.target" ];
  };
}
