{
  config,
  lib,
  pkgs,
  ...
}:

let
  hostCfg = config.prefs.microvmIsolation;
  vmLib = hostCfg.lib;

  enabledNetproxyVms = builtins.filter (vm: vm.enable && vm.netproxy.enable) (
    builtins.attrValues hostCfg.vms
  );
  boundForwardPorts = builtins.filter (p: p != null) (
    map (vm: vm.netproxy.localForwardPort) enabledNetproxyVms
  );

  # Reusable netproxy NixOS guest module composing `baseGuestModule`:
  # layers sing-box TUN proxy, WireGuard gateway, and strict nftables peer isolation.
  netproxyGuestModule =
    vmCfg:
    let
      np = vmCfg.netproxy;
      wgEnabled = hostCfg.wgProxy.enable && vmCfg.wgRole == "server" && vmCfg.wgSubnet != null;
    in
    { lib, pkgs, ... }:
    {
      key = "microvm-guest-netproxy:${vmCfg.name}";
      imports = [ (vmLib.baseGuestModule vmCfg) ];

      microvm = {
        shares = [
          {
            proto = "virtiofs";
            tag = "sing-box-cfg";
            source = np.singBoxConfigDir;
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

        volumes = [
          {
            image = if vmCfg.name == "netproxy" then "netproxy-var.img" else "${vmCfg.name}-singbox.img";
            label = vmLib.mkVolumeLabel (
              if vmCfg.name == "netproxy" then "netproxy-var" else "${vmCfg.name}-sb"
            );
            mountPoint = "/var/lib/sing-box";
            size = np.varVolumeSize;
          }
        ];
      };

      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = lib.mkDefault 1;
        "net.ipv4.conf.all.rp_filter" = lib.mkDefault 2;
        "net.ipv4.conf.default.rp_filter" = lib.mkDefault 2;
      };

      networking.nftables.enable = true;

      # Expose WireGuard and mixed HTTP/SOCKS5 proxy; restrict SSH (22) strictly
      # to the host gateway so compromised client MicroVMs cannot reach sshd.
      services.openssh.openFirewall = lib.mkDefault false;

      networking.firewall = {
        checkReversePath = lib.mkDefault "loose";
        filterForward = lib.mkDefault true;
        allowedTCPPorts = [ np.proxyPort ];
        allowedUDPPorts = [ np.proxyPort ] ++ lib.optional wgEnabled vmCfg.wgPort;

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
          pkgs.iproute2
          pkgs.wireguard-tools
          pkgs.coreutils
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
            listen-port ${toString vmCfg.wgPort} \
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
        wantedBy = lib.mkForce (lib.optional np.enableTunProxy "multi-user.target");
        unitConfig.ConditionPathExists = "/etc/sing-box/config.json";
        serviceConfig = {
          ExecStartPre = lib.mkForce [ "" ];
          ExecStart = lib.mkForce [
            ""
            "${lib.getExe pkgs.sing-box} -D \${STATE_DIRECTORY} -c /etc/sing-box/config.json run"
          ];
          Restart = "on-failure";
          RestartSec = "3s";
        };
      };

      environment.systemPackages = with pkgs; [
        sing-box
        wireguard-tools
        curl
        iproute2
        nftables
      ];
    };
in
{
  options.prefs.microvmIsolation = {
    enableNetproxyLocalForward = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Forward host 127.0.0.1:7890 and [::1]:7890 to the default `netproxy` MicroVM via sandboxed systemd-socket-proxyd. Override per instance via `vms.<name>.netproxy.localForwardPort`.";
    };
    netproxy.enableTunProxy = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Default for starting sing-box (with its TUN interface) automatically inside `netproxy` MicroVMs. Override per instance via `vms.<name>.netproxy.enableTunProxy` or toggle live via `vm-proxy tun on|off [gateway]`.";
    };

    # Extend `vms.<name>` with typed, discoverable `netproxy.*` role options.
    # Instantiate multiple gateways cleanly, e.g.:
    #   prefs.microvmIsolation.vms.netproxy-us.netproxy = {
    #     enable = true;
    #     singBoxConfigDir = "/etc/sing-box-us";
    #     localForwardPort = 7891;
    #   };
    vms = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          let
            isDefault = name == "netproxy";
          in
          {
            options.netproxy = {
              enable = lib.mkEnableOption "netproxy (sing-box TUN + WireGuard proxy gateway) role";

              enableTunProxy = lib.mkOption {
                type = lib.types.bool;
                default = hostCfg.netproxy.enableTunProxy;
                description = "Auto-start sing-box (with TUN capture) on boot inside this MicroVM.";
              };

              singBoxConfigDir = lib.mkOption {
                type = lib.types.str;
                default = if isDefault then "/etc/sing-box" else "/etc/sing-box-${name}";
                description = "Host directory mounted read-only at `/etc/sing-box` inside this MicroVM.";
              };

              proxyPort = lib.mkOption {
                type = lib.types.port;
                default = 7890;
                description = "Mixed HTTP/SOCKS5 listen port exposed by sing-box inside this MicroVM.";
              };

              localForwardPort = lib.mkOption {
                type = lib.types.nullOr lib.types.port;
                default = if isDefault && hostCfg.enableNetproxyLocalForward then 7890 else null;
                description = "Optional host localhost port (127.0.0.1 / [::1]) forwarded to this MicroVM's `proxyPort` via sandboxed systemd-socket-proxyd.";
              };

              varVolumeSize = lib.mkOption {
                type = lib.types.ints.positive;
                default = 1024;
                description = "Persistent ext4 volume size (in MiB) mounted at `/var/lib/sing-box`.";
              };
            };

            config = lib.mkIf config.netproxy.enable {
              roles = [ "netproxy" ];
              description = lib.mkDefault "netproxy (sing-box TUN + WireGuard proxy gateway)";
              autostart = lib.mkDefault true;
              vcpu = lib.mkDefault 2;
              mem = lib.mkDefault 1024;
              user = lib.mkDefault "root";
              isolated = lib.mkDefault false;
              wgRole = lib.mkDefault "server";
              useProxy = lib.mkDefault false;
              guestConfig = netproxyGuestModule config;
            };
          }
        )
      );
    };
  };

  config = lib.mkMerge [
    {
      prefs.microvmIsolation.lib.netproxyGuestModule = netproxyGuestModule;
      # Default single `netproxy` instance.
      prefs.microvmIsolation.vms.netproxy.netproxy.enable = lib.mkDefault true;
    }

    (lib.mkIf hostCfg.enable {
      assertions = [
        {
          assertion = builtins.length boundForwardPorts == builtins.length (lib.unique boundForwardPorts);
          message = "prefs.microvmIsolation.vms: duplicate netproxy.localForwardPort detected across enabled netproxy instances.";
        }
      ];

      systemd.tmpfiles.rules = map (
        vm: "d ${vm.netproxy.singBoxConfigDir} 0755 root root -"
      ) enabledNetproxyVms;

      # Transparent localhost forwarders for any netproxy instance with `netproxy.localForwardPort != null`.
      systemd.sockets = builtins.listToAttrs (
        lib.concatMap (
          vm:
          let
            np = vm.netproxy;
            forwardUnit = "${vm.name}-local-forward";
          in
          lib.optional (np.localForwardPort != null) {
            name = forwardUnit;
            value = {
              description = "Localhost proxy socket forwarded to ${vm.name} MicroVM";
              wantedBy = [ "sockets.target" ];
              socketConfig = {
                ListenStream = [
                  "127.0.0.1:${toString np.localForwardPort}"
                  "[::1]:${toString np.localForwardPort}"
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
            np = vm.netproxy;
            forwardUnit = "${vm.name}-local-forward";
          in
          lib.optional (np.localForwardPort != null) {
            name = forwardUnit;
            value = {
              description = "Forward localhost:${toString np.localForwardPort} to ${vm.name} MicroVM";
              requires = [ "${forwardUnit}.socket" ];
              after = [
                "${forwardUnit}.socket"
                "microvm@${vm.name}.service"
              ];
              serviceConfig = {
                ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=5m ${vm.ip}:${toString np.proxyPort}";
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
    })
  ];
}
