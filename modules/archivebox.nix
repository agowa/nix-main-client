# ArchiveBox - self-hosted web archiving. Every URL you add is fetched and kept as a browsable local
# copy (HTML, WARC, PDF, screenshot, media) in an index that belongs to you.
#
# Shape of this service
# ====================
#
#   container@archivebox.service            systemd-nspawn, started by NixOS from containers.archivebox
#     └── a NixOS system defined right here  (containers.archivebox.config below)
#           archivebox.service               the web UI + scheduler, as its own unprivileged account
#           /data                            bind mount of services.archivebox.dataDir: the archive
#           eth0 -> ve-archivebox            point-to-point veth, one address each side, both families
#
#   privoxy.service (host)                  the only way out: *.onion -> tor, *.i2p -> i2pd, rest direct
#   unbound.service (host)                  names, via networking.hyperlocalDns (modules/services.nix)
#
# Why a NixOS container instead of the upstream image
# ---------------------------------------------------
#
# The first version of this module ran docker.io/archivebox/archivebox under podman. That put the
# interesting part - which programs ArchiveBox may run and talk to - inside bytes pulled from a
# registry, and left everything around it (account ids, egress, proxying through tor/i2pd) to be
# patched on the outside. Here the container *is* configuration: its root filesystem is built by
# Nix from pkgs/archivebox (hash-pinned PyPI distributions - nixpkgs removed archivebox itself on
# 2025-08-01, see BUGS.md item 36), so adding an extractor means adding a package and a manifest,
# not rebuilding somebody else's Dockerfile.
#
# Why it is constrained the way it is
# ----------------------------------
#
#   * The container has no route to anything but this machine: nixos-container gives it a default
#     route through the host, and with egress = "proxy-only" (default) its first unit deletes that
#     route again. Everything ArchiveBox fetches therefore goes through privoxy on the host - which
#     is also what makes *.onion and *.i2p work at all, since only tor and i2pd can carry them.
#   * No user namespace (containers.<name>.privateUsers stays "no"), because /data is shared with
#     the host and a picked uid range would make every file in the archive belong to nobody there.
#     The price is that root inside the container is root outside, which is why nspawn's capability
#     set is trimmed and the service itself runs unprivileged with most of systemd's sandbox on.
#   * No account ids anywhere: users.users.archivebox declares no uid/gid in either system, so Nix
#     picks free ones at activation (a pinned 911 would eventually collide with a package that
#     claims it). The container owns /data itself - its own root fixes the ownership on startup.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.archivebox;
  c = cfg.container;
  proxy = cfg.proxy;

  inherit (lib) mkEnableOption mkIf mkMerge mkOption optionals types literalExpression;

  # No underscores: the nixos-container module rejects them, and the name becomes a machine name.
  containerName = "archivebox";

  # Host side of the veth pair. systemd-nspawn creates it when the container starts and
  # containers.<name>.hostAddress is what NixOS then assigns to it.
  hostInterface = "ve-${containerName}";

  archiveboxPkg = pkgs.callPackage ../pkgs/archivebox { inherit (cfg) extraManifests; };

  # Where tor and i2pd accept SOCKS on this machine. Both are loopback-only services of the host
  # (modules/tor.nix, modules/i2pd.nix); privoxy runs on the host too, which is exactly why it can
  # reach them while the container cannot.
  torSocksAddress =
    if proxy.torSocksPort != null then
      "127.0.0.1:${toString proxy.torSocksPort}"
    else
      "127.0.0.1:${toString config.services.tor.client.socksListenAddress.port}";

  i2pSocksAddress =
    if proxy.i2pSocksPort != null then
      "127.0.0.1:${toString proxy.i2pSocksPort}"
    else
      "127.0.0.1:${toString config.services.i2pd.settings.socksproxy.port}";

  # What the archivebox process sees as its way out. Everything goes to one address - privoxy on the
  # host's side of the veth - and lower_case so tools that only read the lowercase form find it too.
  proxyUrl = "http://${c.hostAddress}:${toString proxy.port}";

  proxyEnvironment = {
    http_proxy = proxyUrl;
    https_proxy = proxyUrl;
    all_proxy = proxyUrl;
    HTTP_PROXY = proxyUrl;
    HTTPS_PROXY = proxyUrl;
    ALL_PROXY = proxyUrl;
    # The web UI, the health endpoint and anything else local must not be sent through the proxy.
    no_proxy = "localhost,127.0.0.1,::1,${c.localAddress},${c.localAddress6}";
    NO_PROXY = "localhost,127.0.0.1,::1,${c.localAddress},${c.localAddress6}";
  };

  # Runs as root *inside* the container before ArchiveBox starts: /data is a bind mount of a host
  # directory that NixOS created as root, and only the container's own root knows which uid its
  # archivebox account was given. Idempotent - it only touches the top-level directory, never the
  # contents, so an archive with a million files does not get walked on every start.
  prepareDataDir = pkgs.writeShellApplication {
    name = "archivebox-prepare-data-dir";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      install -d -m 0750 /data
      chown archivebox:archivebox /data
    '';
  };

  # Runs as the archivebox account after the directory is owned by it: an empty /data becomes a
  # collection, an existing one gets its migrations applied. Upstream's image did both inside its
  # server command (`server --init`); 0.9.77 moved that out, and `--quick` is the "migrate without
  # re-hashing every snapshot directory" path. Nothing here installs dependencies at runtime - an
  # ArchiveBox container gets its programs from Nix, not from pip or apt during boot.
  initCollection = pkgs.writeShellApplication {
    name = "archivebox-init-collection";
    runtimeInputs = [ archiveboxPkg ];
    text = ''
      if [ ! -e index.sqlite3 ]; then
        echo "initialising a new ArchiveBox collection in $(pwd)"
        exec archivebox init
      fi
      exec archivebox init --quick
    '';
  };

  # The container's own network setup, as a module for containers.<name>.config.
  containerConfig =
    { config, pkgs, ... }:
    {
      system.stateVersion = lib.trivial.release;

      networking.hostName = containerName;

      # nixos-container brings eth0 up itself (container-init), so nothing inside should hand the
      # interface to networkd or run a second resolver stack: systemd-resolved would claim
      # /etc/resolv.conf and have no upstream to ask. Names come from the host's Unbound, which
      # listens on c.hostAddress / c.hostAddress6 (see networking.hyperlocalDns in services.nix).
      networking.useDHCP = false;
      # With networkd and resolved off, NixOS writes /etc/resolv.conf straight from the two
      # nameservers below instead of pointing it at a stub resolver that has nothing upstream.
      networking.useNetworkd = false;
      services.resolved.enable = false;
      networking.resolvconf.enable = false;
      networking.nameservers = [ c.hostAddress6 c.hostAddress ];

      users.groups.archivebox = { };
      users.users.archivebox = {
        description = "ArchiveBox";
        isSystemUser = true;
        group = "archivebox";
        home = "/data";
        shell = pkgs.shadow + "/bin/nologin";
        # No uid and no gid: Nix assigns both when the container is first activated. Nothing here
        # needs to know the numbers - /data is chowned by name in preStart below.
      };

      # `nixos-container run archivebox -- archivebox status` (or machinectl shell) should find the
      # same command the service runs, with the same helpers on PATH as it has.
      environment.systemPackages = [ archiveboxPkg ] ++ cfg.extractorPackages;

      systemd.services.archivebox = {
        description = "ArchiveBox web archiver";
        wantedBy = [ "multi-user.target" ];
        # Nothing to wait for: nixos-container's own init script has already brought eth0 up (with
        # the addresses from containers.archivebox.*) before this guest's systemd starts, and there is
        # no networkd in here that a network-online.target could meaningfully wait for.
        after = [ "network.target" ];

        path = cfg.extractorPackages;

        environment = proxyEnvironment // {
          # ArchiveBox' collection is simply the process' working directory (DATA_DIR = getcwd()),
          # so WorkingDirectory below is what places it in /data; HOME and the cache go there too to
          # keep every byte this service produces inside the one bind mount.
          HOME = "/data";
          XDG_CACHE_HOME = "/data/.cache";
          XDG_DATA_HOME = "/data/.local/share";
          TMPDIR = "/tmp";

          # abxpkg resolves the browser through shutil.which() over PATH, which would otherwise look
          # for a distro chrome in /usr/bin and find nothing.
          CHROME_BINARY = "${pkgs.chromium}/bin/chromium";
          # ArchiveBox' own "am I in a container" flag: it relaxes the checks that assume a terminal
          # user who can fix permissions by hand, and it is what upstream's image sets as well.
          IN_DOCKER = "1";
        };

        serviceConfig = {
          ExecStartPre = [
            # "+" runs this as root: only the container's own root can chown the bind mount to the
            # uid that its activation gave the archivebox account.
            "+${prepareDataDir}/bin/archivebox-prepare-data-dir"
            # without "+", so as User=archivebox below: create or migrate the collection
            "${initCollection}/bin/archivebox-init-collection"
          ];
          # The positional argument overrides BIND_ADDR, whose default is 127.0.0.1:5797 - inside a
          # container that loopback belongs to nobody else, so binding there would make the UI
          # unreachable even from the host. ArchiveBox' own advice (it rejects non-numeric bind
          # addresses) is to bind 0.0.0.0 and name the public origin through BASE_URL.
          ExecStart = "${archiveboxPkg}/bin/archivebox server 0.0.0.0:${toString cfg.port}";

          User = "archivebox";
          Group = "archivebox";
          WorkingDirectory = "/data";
          Restart = "on-failure";
          RestartSec = "5s";
          UMask = "0027";

          # The archive is the only thing this service may write; everything else it reads comes out
          # of the read-only /nix/store bind mount nspawn gives it.
          ProtectSystem = "strict";
          ReadWritePaths = [ "/data" ];
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          LockPersonality = true;
          RestrictSUIDSGID = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
          AmbientCapabilities = [ ];
          SystemCallArchitectures = "native";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
            # chromium reads interface information over netlink; nothing here may open raw sockets.
            "AF_NETLINK"
          ];
          # Deliberately *not* set: MemoryDenyWriteExecute, which V8's JIT in the headless chromium
          # used for screenshots and PDFs cannot live with.
          LimitNOFILE = 65536;
        };
      };

      # egress = "proxy-only": drop the default route nixos-container installed so that the only
      # destination this container can reach is the host's own address on the veth link - where
      # privoxy and Unbound answer. Without a route there is nothing to firewall: an extractor that
      # ignores *_proxy and dials out fails instead of quietly leaking the machine's clearnet address.
      systemd.services.archivebox-no-default-route = mkIf (c.egress == "proxy-only") {
        description = "Remove the default route from the ArchiveBox container";
        wantedBy = [ "multi-user.target" ];
        before = [ "archivebox.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ip route del default 2>/dev/null || true
          ip -6 route del default 2>/dev/null || true
        '';
      };

      # journald inside the container is linked to the host's (--link-journal=try-guest), so its
      # entries end up in the machine's journal. Cap what it may keep on disk here: this container
      # archives pages, and a chatty extractor should not be able to fill the archive volume.
      services.journald.settings.Journal.SystemMaxUse = "64M";
    };

in
{
  options.services.archivebox = {
    enable = mkEnableOption "ArchiveBox, the self-hosted web archiver";

    port = mkOption {
      type = types.port;
      default = 5797;
      description = ''
        Port ArchiveBox listens on inside the container. With
        <option>services.archivebox.loopbackPublish</option> it is also reachable on the host's
        loopback at the same number, which is what `ssh -L 5797:127.0.0.1:5797 PC-001` connects to.
      '';
    };

    loopbackPublish = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether the host redirects its own <literal>127.0.0.1:port</literal> and
        <literal>[::1]:port</literal> to the container, so that the usual SSH tunnel recipe works
        unchanged. Off means the UI is only reachable at the container's veth address.
      '';
    };

    dataDir = mkOption {
      type = types.str;
      default = "/var/lib/archivebox";
      description = ''
        Host directory bind-mounted to <literal>/data</literal> inside the container: the SQLite
        index, every snapshot and ArchiveBox' own settings. This is the archive itself - point it at
        a real filesystem if the default location is not on one, and include it in backups. Files
        inside are owned by an id Nix picked inside the container, so read them as root or tar them.
      '';
    };

    extraManifests = mkOption {
      type = types.listOf types.path;
      default = [ ];
      example = literalExpression "[ ./plugins/archivebox-telegram.nix ]";
      description = ''
        Generated wheel manifests installed into the container's ArchiveBox environment next to the
        base one - the extension point for extractors and plugins that nixpkgs does not carry. Run
        <filename>scripts/archivebox-lock.py</filename> to produce one; see pkgs/archivebox.
      '';
    };

    extractorPackages = mkOption {
      type = types.listOf types.package;
      default = with pkgs; [
        git
        curl
        wget
        nodejs
        yt-dlp
        chromium # screenshots and PDFs; drop it if you only want HTML/WARC
      ];
      description = ''
        Programs put on the PATH of the ArchiveBox service (and inside the container's shell), which
        is how its extractors find a browser, a downloader and a git. Each one is built by Nix, so
        adding an extractor that shells out is one entry here plus, if it needs python code, an
        <option>extraManifests</option> file.
      '';
    };

    container = {
      autoStart = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether <filename>container@${containerName}.service</filename> is pulled in by
          <filename>machines.target</filename> at boot. This is the option NixOS' container module
          uses for autostart - the unit itself always exists once this module is enabled.
        '';
      };

      egress = mkOption {
        type = types.enum [ "proxy-only" "nat" ];
        default = "proxy-only";
        description = ''
          <literal>proxy-only</literal> (default) leaves the container with no route off this link:
          every fetch goes through privoxy, which decides tor / i2pd / direct.
          <literal>nat</literal> keeps the default route and masquerades both families out of the
          uplink, so the container can also reach the network by itself - dual-stack either way, and
          the IPv6-first variant (NAT64 + DNS64) only needs the dns64 block that is already stubbed
          into modules/services.nix plus a tayga NAT64 gateway.
        '';
      };

      uplink = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "vlan10";
        description = ''
          Interface to masquerade out of when <option>container.egress</option> is
          <literal>nat</literal>. Null means the machine's current default-route device cannot be
          guessed, so it has to be named there.
        '';
      };

      hostAddress = mkOption {
        type = types.str;
        default = "10.79.0.1";
        description = "IPv4 address of the host's end of the container link.";
      };

      localAddress = mkOption {
        type = types.str;
        default = "10.79.0.2";
        description = "IPv4 address given to the container.";
      };

      hostAddress6 = mkOption {
        type = types.str;
        default = "fd5c:8a1e:7d34::1";
        description = ''
          IPv6 address of the host's end of the container link. The default is a locally assigned
          ULA (RFC 4193); change both v6 addresses if this machine already uses that space.'';
      };

      localAddress6 = mkOption {
        type = types.str;
        default = "fd5c:8a1e:7d34::2";
        description = "IPv6 address given to the container.";
      };

      memoryMax = mkOption {
        type = types.nullOr types.str;
        default = "6G";
        example = "2G";
        description = ''
          Memory ceiling for the whole container (unit <filename>container@${containerName}</filename>,
          so ArchiveBox, chromium and its own journald together). Null leaves it unlimited.
        '';
      };

      ephemeral = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Run the container's root filesystem from a throwaway copy that is discarded on shutdown.
          The archive in <option>services.archivebox.dataDir</option> is a bind mount and survives;
          everything else - installed state, logs - does not. Useful for testing a change without
          touching the real machine.
        '';
      };
    };

    proxy = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether to run the privoxy instance that gives ArchiveBox its *.onion and *.i2p routes.
          With <option>services.archivebox.container.egress</option> left at
          <literal>proxy-only</literal>, turning this off leaves the container with no way out at all.
        '';
      };

      port = mkOption {
        type = types.port;
        default = 8226;
        description = ''
          Port privoxy listens on, both on loopback and on the host's end of the container link. It
          is opened in the firewall for <filename>${hostInterface}</filename> only.
        '';
      };

      torSocksPort = mkOption {
        type = types.nullOr types.port;
        default = null;
        description = ''
          SOCKS port to send *.onion through. Null follows
          <option>services.tor.client.socksListenAddress</option>.
        '';
      };

      i2pSocksPort = mkOption {
        type = types.nullOr types.port;
        default = null;
        description = ''
          SOCKS port to send *.i2p through. Null follows
          <literal>services.i2pd.settings.socksproxy.port</literal>.
        '';
      };
    };
  };

  config = mkMerge [
    # This machine runs ArchiveBox; modules/vm.nix switches it off again for the throwaway VM.
    { services.archivebox.enable = true; }

    (mkIf cfg.enable {
      warnings = optionals (!config.services.tor.enable) [
        "services.archivebox: tor is disabled, so *.onion URLs will fail at the proxy."
      ] ++ optionals (!config.services.i2pd.enable) [
        "services.archivebox: i2pd is disabled, so *.i2p URLs will fail at the proxy."
      ];

      assertions = [
        {
          assertion = c.egress == "proxy-only" -> cfg.proxy.enable;
          message = ''
            services.archivebox.container.egress = "proxy-only" needs services.archivebox.proxy.enable,
            otherwise the container has no route to anything and cannot fetch a single page.'';
        }
        {
          assertion = c.egress == "nat" -> c.uplink != null;
          message = ''
            services.archivebox.container.egress = "nat" needs services.archivebox.container.uplink:
            the interface to masquerade out of cannot be guessed on this machine.'';
        }
      ];

      # NixOS containers: pulls in systemd-nspawn, nixos-container and the container@ template.
      boot.enableContainers = true;

      users.users.root = { };

      # ---------------------------------------------------------------------
      # The container itself - see containerConfig above for what runs inside.
      # ---------------------------------------------------------------------
      containers.${containerName} = {
        autoStart = c.autoStart;
        privateNetwork = true; # veth pair, nothing of the host's network visible

        hostAddress = c.hostAddress;
        localAddress = c.localAddress;
        hostAddress6 = c.hostAddress6;
        localAddress6 = c.localAddress6;

        ephemeral = c.ephemeral;
        restartIfChanged = true; # a rebuild that changes the container's config restarts it

        # First activation inside runs switch-to-configuration, which is not instant on a cold store.
        timeoutStartSec = "10min";

        bindMounts."/data" = {
          hostPath = cfg.dataDir;
          isReadOnly = false;
        };

        # nspawn's own defaults already drop most capabilities and mount /proc, /sys and an unshared
        # /dev for us. CAP_NET_RAW goes because nothing in here needs to craft packets (chromium
        # included), which also takes ping/traceroute-style probing away from a compromised renderer.
        extraFlags = [
          "--drop-capability=cap_net_raw"
          "--no-new-privileges=yes"
        ];

        config = containerConfig;
      };

      # The bind source has to exist before nspawn starts, or the container would find a directory
      # created by whoever noticed it was missing. Root-owned on purpose: the account that will own
      # it is chosen inside the container, and its first unit chowns this by name.
      systemd.tmpfiles.rules = [ "d ${cfg.dataDir} 0750 root root -" ];

      # The unit NixOS generates for every entry of `containers`. Ordering and limits only - the
      # module owns its ExecStart, and autoStart above is what pulls it into machines.target.
      systemd.services."container@${containerName}" = {
        after = [ "systemd-tmpfiles-setup.service" ];
        serviceConfig.MemoryMax = c.memoryMax;
      };

      # ---------------------------------------------------------------------
      # Names: the host's own resolver, on this link only.
      # ---------------------------------------------------------------------
      networking.hyperlocalDns.extraInterfaces = [ c.hostAddress c.hostAddress6 ];
      networking.hyperlocalDns.extraAccessControl = [
        "${c.localAddress}/32 allow"
        "${c.localAddress6}/128 allow"
      ];

      # ---------------------------------------------------------------------
      # Egress: privoxy for everything, and nothing else.
      # ---------------------------------------------------------------------
      # Privoxy rather than the two proxies one would reach for first: HAProxy is a load balancer -
      # clients cannot point http_proxy at it, so it cannot route a browser's or a downloader's choice
      # of destination by name. Squid can, but has no SOCKS upstream support (a feature request older
      # than most distributions), which would leave tor's HTTPTunnelPort and i2pd's HTTP proxy as the
      # only way to hand them anything - both refuse CONNECT, so every https://<name>.onion would fail.
      # Privoxy is a forward proxy whose `forward' rules take a destination pattern plus a SOCKS5
      # upstream, which is exactly this routing, and it caches nothing on the side.
      services.privoxy = mkIf cfg.proxy.enable {
        enable = true;

        settings = {
          # Loopback plus both families of the container link - there is deliberately no wildcard
          # listener, so this proxy cannot be reached from the LAN even if a firewall rule elsewhere
          # opens its port. Privoxy has no free-bind option, hence the ordering on the unit below:
          # ve-archivebox only exists while the container runs.
          listen-address = [
            "127.0.0.1:${toString proxy.port}"
            "[::1]:${toString proxy.port}"
            "${c.hostAddress}:${toString proxy.port}"
            "[${c.hostAddress6}]:${toString proxy.port}"
          ];

          # Privoxy serves localhost by default; the container is a separate network namespace whose
          # source address has to be named here or every request is refused.
          permit-access = [
            "127.0.0.0/8"
            "::1/128"
            "${c.localAddress}"
            "${c.localAddress6}/128"
          ];

          # The routing this whole module exists for: hidden services through their own network,
          # everything else direct from the host. Patterns are matched in order against the whole URL
          # (host + path), so `\.' is a literal dot and the trailing `/` is what makes the pattern
          # match `<anything>.onion/<anything>`; the catch-all goes last.
          #
          # socks5t means SOCKS5 with the *remote* side resolving the name - the only way a .onion or
          # .i2p name means anything, since no clearnet DNS can answer for them - and it tunnels
          # CONNECT rather than refusing it, which tor's HTTPTunnelPort and i2pd's HTTP proxy both do.
          # That is what keeps an https://<name>.onion snapshot possible at all.
          forward = [
            "\\.onion/ socks5t://${torSocksAddress}/"
            "\\.i2p/ socks5t://${i2pSocksAddress}/"
            "/ <direct>"
          ];

          # Nothing here is a human-facing proxy: no toggle UI, no remote reconfiguration, no
          # editing of action files, and upstream credentials are never forwarded (a proxy that
          # archives other people's pages has no business passing an authenticating header on).
          enable-toggle = false;
          enable-remote-toggle = false;
          enable-remote-http-toggle = false;
          enable-edit-actions = false;
          enable-proxy-authentication-forwarding = false;

          # ArchiveBox pipelines snapshots; a stalled tor circuit should fail the snapshot rather
          # than sit on it forever (values are seconds, and these are privoxy's own defaults for
          # connect/read raised for hidden-service latency).
          connect-timeout = 60;
          socket-timeouts = "connect-read=120000,connect-write=120000,data-after-connect=120000";
        };
      };

      systemd.services.privoxy = mkIf cfg.proxy.enable {
        after = [ "container@${containerName}.service" ];
        # Not `requires`: a stopped container must not take the host's proxy down with it, and the
        # container does not need privoxy to boot - only to fetch anything.
        serviceConfig.Restart = "on-failure";
        serviceConfig.RestartSec = "10s";
        # Privoxy has no free-bind, so binding the container link fails while the container is down;
        # retrying forever beats a permanently failed unit.
        unitConfig.StartLimitIntervalSec = 0;
      };

      # The container talks to the host across ve-archivebox; those are INPUT packets and would be
      # dropped like any other inbound connection. Loopback needs no rule, and no interface other
      # than this one gets these ports - which is what keeps privoxy unreachably from the LAN.
      networking.firewall.interfaces.${hostInterface} = mkIf cfg.proxy.enable {
        allowedTCPPorts = [ proxy.port 53 ];
        allowedUDPPorts = [ 53 ];
      };

      # egress = "nat": keep nixos-container's default route and make it mean something, for both
      # families. Masquerading (rather than a routed prefix) keeps the container out of the LAN's
      # address space and out of the reply path of anything that does not know it exists.
      networking.nat = mkIf (c.egress == "nat") {
        enable = true;
        externalInterface = c.uplink;
        internalInterfaces = [ hostInterface ];
        internalIPs = [ "${c.localAddress}/32" ];
        enableIPv6 = true;
        internalIPv6s = [ "${c.localAddress6}/128" ];
      };

      # ---------------------------------------------------------------------
      # Reaching the UI from the host, and nothing else.
      # ---------------------------------------------------------------------
      systemd.services."archivebox-loopback-publish" = mkIf cfg.loopbackPublish {
        description = "Publish the ArchiveBox container on this machine's loopback";
        after = [ "container@${containerName}.service" ];
        wants = [ "container@${containerName}.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # The container answers on its veth address only. A DNAT of locally generated traffic to
        # loopback keeps `http://127.0.0.1:5797` (and therefore the documented SSH tunnel) working;
        # route_localnet is what lets the IPv4 half of that through, and it is turned back off when
        # this unit stops. The IPv6 half needs no such flag, which is why both are set up here.
        script = ''
          ${pkgs.procps}/bin/sysctl -qw net.ipv4.conf.all.route_localnet=1
          ${pkgs.iptables}/bin/iptables -t nat -A OUTPUT -d 127.0.0.1/32 -p tcp \
            --dport ${toString cfg.port} -j DNAT --to-destination ${c.localAddress}:${toString cfg.port}
          ${pkgs.iptables}/bin/ip6tables -t nat -A OUTPUT -d ::1/128 -p tcp \
            --dport ${toString cfg.port} -j DNAT --to-destination [${c.localAddress6}]:${toString cfg.port}
        '';
        postStop = ''
          ${pkgs.procps}/bin/sysctl -qw net.ipv4.conf.all.route_localnet=0 || true
          ${pkgs.iptables}/bin/iptables -t nat -D OUTPUT -d 127.0.0.1/32 -p tcp \
            --dport ${toString cfg.port} -j DNAT --to-destination ${c.localAddress}:${toString cfg.port} || true
          ${pkgs.iptables}/bin/ip6tables -t nat -D OUTPUT -d ::1/128 -p tcp \
            --dport ${toString cfg.port} -j DNAT --to-destination [${c.localAddress6}]:${toString cfg.port} || true
        '';
      };

      # One command on the host for the everyday things (status, add, manage createsuperuser), which
      # runs inside the running container rather than starting a second copy: the SQLite index in
      # /data belongs to the server process and two writers would fight over it. nsenter is used
      # rather than machinectl/nixos-container run because it needs neither a bus address nor the
      # nixos-container package the module builds with its own state directory baked in, and because
      # -n puts the command in the container's network namespace where the server actually answers.
      environment.systemPackages = [
        (pkgs.writeShellApplication {
          name = "archivebox";
          runtimeInputs = [ pkgs.util-linux pkgs.systemd ];
          text = ''
            unit=container@${containerName}.service
            pid="$(systemctl show -p MainPID --value "$unit")"
            if [ "$pid" = "" ] || [ "$pid" = "0" ]; then
              echo "archivebox: $unit is not running - look at 'systemctl status $unit'" >&2
              exit 1
            fi
            # runuser, so files created by `archivebox add` belong to the archive's account and not
            # to root; nsenter's -m -p -u -i -n is the container's own namespace set. Both paths are
            # store paths rather than /run/current-system/sw/bin lookups: host and container share
            # one /nix/store, so these exist inside unchanged and do not depend on what the guest's
            # profile happens to contain.
            exec nsenter -t "$pid" -m -p -u -i -n -- \
              ${pkgs.util-linux}/bin/runuser -u archivebox -- \
              ${archiveboxPkg}/bin/archivebox "$@"
          '';
        })
      ];
    })
  ];
}
