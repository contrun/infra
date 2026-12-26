{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  vmLib = cfg.lib;
  guestPkgs = vmLib.guestPkgs;

  resolveSettings =
    vmCfg:
    let
      s = vmCfg.settings;
      isDefault = vmCfg.name == "netproxy";
    in
    {
      enableTunProxy = s.enableTunProxy or cfg.netproxy.enableTunProxy;
      singBoxConfigDir =
        s.singBoxConfigDir or (if isDefault then "/etc/sing-box" else "/etc/sing-box-${vmCfg.name}");
      proxyPort = s.proxyPort or 7890;
      wgPort = s.wgPort or vmLib.wgPort;
      localForwardPort =
        if s ? localForwardPort then
          s.localForwardPort
        else if isDefault && cfg.enableNetproxyLocalForward then
          7890
        else
          null;
      varVolumeSize = s.varVolumeSize or 1024;
    };

  enabledNetproxyVms = builtins.filter (vm: vm.enable && vm.profile == "netproxy") (
    builtins.attrValues cfg.vms
  );
  boundForwardPorts = builtins.filter (p: p != null) (
    map (vm: (resolveSettings vm).localForwardPort) enabledNetproxyVms
  );
in
{
  options.prefs.microvmIsolation = {
    enableNetproxyLocalForward = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Forward host 127.0.0.1:7890 and [::1]:7890 to the default `netproxy` MicroVM via sandboxed systemd-socket-proxyd. Extra instances can set `settings.localForwardPort`.";
    };
    netproxy.enableTunProxy = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Default for starting sing-box (with its TUN interface) automatically inside `netproxy` profile instances. Override per instance via `settings.enableTunProxy` or toggle live via `vm-proxy tun on|off [gateway]`.";
    };
  };

  config = lib.mkMerge [
    {
      # Reusable `netproxy` profile: WireGuard gateway + sing-box TUN proxy.
      # Instantiate multiple gateways cleanly, e.g.:
      #   prefs.microvmIsolation.vms.netproxy-us = {
      #     profile = "netproxy";
      #     settings = { singBoxConfigDir = "/etc/sing-box-us"; localForwardPort = 7891; };
      #   };
      prefs.microvmIsolation.profiles.netproxy = {
        defaults = {
          description = "netproxy (sing-box TUN + WireGuard proxy gateway)";
          autostart = true;
          vcpu = 2;
          mem = 1024;
          user = "root";
          isolated = false;
          wgRole = "server";
          useProxy = false;
        };

        mkGuest =
          { vmCfg }:
          let
            s = resolveSettings vmCfg;
            wgEnabled = cfg.wgProxy.enable && vmCfg.wgRole == "server" && vmCfg.wgSubnet != null;
          in
          {
            pkgs = guestPkgs;
            inherit (vmCfg) autostart;

            config = lib.mkMerge [
              (vmLib.mkBaseGuest {
                inherit vmCfg;
                extraShares = [
                  {
                    proto = "virtiofs";
                    tag = "sing-box-cfg";
                    source = s.singBoxConfigDir;
                    mountPoint = "/etc/sing-box";
                    readOnly = true;
                  }
                ]
                ++ lib.optional wgEnabled {
                  proto = "virtiofs";
                  tag = "wg-keys";
                  source = "${vmLib.wgKeyDir}/${vmCfg.name}";
                  mountPoint = "/run/wg-proxy-keys";
                  readOnly = true;
                };
                extraVolumes = [
                  {
                    image = "${vmCfg.name}-var.img";
                    label = vmLib.mkVolumeLabel "${vmCfg.name}-var";
                    mountPoint = "/var/lib/sing-box";
                    size = s.varVolumeSize;
                  }
                ];
              })
              {
                boot.kernel.sysctl = {
                  "net.ipv4.ip_forward" = 1;
                  "net.ipv4.conf.all.rp_filter" = 2;
                  "net.ipv4.conf.default.rp_filter" = 2;
                };

                networking.nftables.enable = true;

                # Expose WireGuard and mixed HTTP/SOCKS5 proxy; restrict SSH (22) strictly
                # to the host gateway so compromised client MicroVMs cannot reach sshd.
                services.openssh.openFirewall = false;

                networking.firewall = {
                  checkReversePath = "loose";
                  filterForward = true;
                  allowedTCPPorts = [ s.proxyPort ];
                  allowedUDPPorts = [ s.proxyPort ] ++ lib.optional wgEnabled s.wgPort;

                  # Critical for sing-box `auto_redirect: true`:
                  # sing-box redirects forwarded TCP/UDP flows from `wg-proxy` in prerouting (`redirect to :<ephemeral>`),
                  # which delivers packets to the local `input` hook with `ct status dnat` (NOT `forward`).
                  extraInputRules = ''
                    ip saddr ${vmLib.gateway} tcp dport 22 accept comment "Allow host SSH to ${vmCfg.name}"
                    iifname "wg-proxy" ct status dnat accept comment "Allow sing-box auto_redirect from WireGuard peers"
                    iifname "singtun*" accept comment "Allow sing-box TUN stack local delivery"
                  '';

                  # Strict peer-to-peer and RFC1918/Tailscale isolation inside the WireGuard tunnel.
                  extraForwardRules = ''
                    iifname "wg-proxy" oifname "wg-proxy" drop comment "Block peer-to-peer traffic between MicroVMs"
                    iifname "wg-proxy" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop comment "Block tunnel peers from private/LAN/Tailscale"
                    iifname "wg-proxy" accept comment "Allow tunnel peers to public internet or singtun"
                    iifname "singtun*" oifname "wg-proxy" accept comment "Allow sing-box TUN replies to tunnel peers"
                  '';
                };

                # Enforce tunnel peer isolation BEFORE sing-box's prerouting auto_redirect hooks
                # (dstnat - 1 / dstnat + 2). Leaves 198.18.0.0/15 (sing-box fakeip) untouched.
                networking.nftables.tables.wg-isolation = lib.mkIf wgEnabled {
                  family = "inet";
                  content = ''
                    chain prerouting {
                      type filter hook prerouting priority mangle - 10; policy accept;
                      iifname "wg-proxy" ip daddr ${vmCfg.wgIp} icmp type echo-request accept comment "Allow ping to wg-proxy gateway"
                      iifname "wg-proxy" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop comment "Block tunnel peers from private/LAN/Tailscale/${vmCfg.name} before sing-box"
                      iifname "wg-proxy" ip6 daddr { fd00::/8, fe80::/10 } drop comment "Block tunnel peers from private IPv6 before sing-box"
                    }
                  '';
                };

                # Masquerade direct outbound traffic from wg-proxy (when sing-box TUN is stopped)
                # while preserving real peer source IPs into singtun*.
                networking.nftables.tables.wg-nat = lib.mkIf wgEnabled {
                  family = "ip";
                  content = ''
                    chain postrouting {
                      type nat hook postrouting priority srcnat; policy accept;
                      ip saddr ${vmCfg.wgSubnet}.0/24 oifname != { "wg-proxy", "singtun*" } masquerade
                    }
                  '';
                };

                systemd.services.wg-proxy = lib.mkIf wgEnabled {
                  description = "WireGuard proxy gateway server inside ${vmCfg.name} MicroVM";
                  after = [ "network-online.target" ];
                  wants = [ "network-online.target" ];
                  wantedBy = [ "multi-user.target" ];
                  unitConfig.ConditionPathExists = [
                    "/run/wg-proxy-keys/private.key"
                    "/run/wg-proxy-keys/peers.conf"
                  ];
                  path = [
                    guestPkgs.iproute2
                    guestPkgs.wireguard-tools
                    guestPkgs.coreutils
                  ];
                  serviceConfig = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                  };
                  script = ''
                    set -euo pipefail
                    ip link del dev wg-proxy 2>/dev/null || true
                    ip link add dev wg-proxy type wireguard
                    ip address add ${vmCfg.wgIp}/24 dev wg-proxy
                    wg set wg-proxy \
                      listen-port ${toString s.wgPort} \
                      private-key /run/wg-proxy-keys/private.key
                    wg addconf wg-proxy /run/wg-proxy-keys/peers.conf
                    ip link set mtu 1420 up dev wg-proxy
                  '';
                  preStop = ''
                    ip link del dev wg-proxy 2>/dev/null || true
                  '';
                };

                services.sing-box.enable = true;

                systemd.services.sing-box = {
                  after = [
                    "network-online.target"
                    "wg-proxy.service"
                  ];
                  wants = [ "network-online.target" ];
                  wantedBy = lib.mkForce (lib.optional s.enableTunProxy "multi-user.target");
                  unitConfig.ConditionPathExists = "/etc/sing-box/config.json";
                  serviceConfig = {
                    ExecStartPre = lib.mkForce [ "" ];
                    ExecStart = lib.mkForce [
                      ""
                      "${lib.getExe guestPkgs.sing-box} -D \${STATE_DIRECTORY} -c /etc/sing-box/config.json run"
                    ];
                    Restart = "on-failure";
                    RestartSec = "3s";
                  };
                };

                environment.systemPackages = with guestPkgs; [
                  sing-box
                  wireguard-tools
                  curl
                  iproute2
                  nftables
                ];
              }
            ];
          };
      };

      # Default single `netproxy` instance (inherits all defaults from `profiles.netproxy`).
      prefs.microvmIsolation.vms.netproxy.profile = lib.mkDefault "netproxy";
    }

    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = builtins.length boundForwardPorts == builtins.length (lib.unique boundForwardPorts);
          message = "prefs.microvmIsolation.vms (profile='netproxy'): duplicate settings.localForwardPort detected across enabled netproxy instances.";
        }
      ];

      systemd.tmpfiles.rules = map (
        vm: "d ${(resolveSettings vm).singBoxConfigDir} 0755 root root -"
      ) enabledNetproxyVms;

      # Transparent localhost forwarders for any netproxy instance with `settings.localForwardPort != null`.
      systemd.sockets = builtins.listToAttrs (
        lib.concatMap (
          vm:
          let
            s = resolveSettings vm;
            forwardUnit = "${vm.name}-local-forward";
          in
          lib.optional (s.localForwardPort != null) {
            name = forwardUnit;
            value = {
              description = "Localhost proxy socket forwarded to ${vm.name} MicroVM";
              wantedBy = [ "sockets.target" ];
              socketConfig = {
                ListenStream = [
                  "127.0.0.1:${toString s.localForwardPort}"
                  "[::1]:${toString s.localForwardPort}"
                ];
                ReusePort = true;
              };
            };
          }
        ) enabledNetproxyVms
      );

      systemd.services = builtins.listToAttrs (
        lib.concatMap (
          vm:
          let
            s = resolveSettings vm;
            forwardUnit = "${vm.name}-local-forward";
          in
          lib.optional (s.localForwardPort != null) {
            name = forwardUnit;
            value = {
              description = "Forward localhost:${toString s.localForwardPort} to ${vm.name} MicroVM";
              requires = [ "${forwardUnit}.socket" ];
              after = [
                "${forwardUnit}.socket"
                "microvm@${vm.name}.service"
              ];
              serviceConfig = {
                ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=5m ${vm.ip}:${toString s.proxyPort}";
                DynamicUser = true;
                NoNewPrivileges = true;
                PrivateTmp = true;
                PrivateDevices = true;
                ProtectSystem = "strict";
                ProtectHome = true;
                ProtectKernelTunables = true;
                ProtectKernelModules = true;
                ProtectControlGroups = true;
                RestrictAddressFamilies = [
                  "AF_INET"
                  "AF_INET6"
                ];
              };
            };
          }
        ) enabledNetproxyVms
      );

      environment.systemPackages = map (vm: vmLib.vmCtl vm.name) enabledNetproxyVms;
    })
  ];
}
