{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  vmCfg = cfg.vms.netproxy;
  vmLib = cfg.lib;
  guestPkgs = vmLib.guestPkgs;
  wgEnabled = cfg.wgProxy.enable;
in
{
  options.prefs.microvmIsolation = {
    enableNetproxyLocalForward = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Forward host 127.0.0.1:7890 and [::1]:7890 to netproxy MicroVM via sandboxed systemd-socket-proxyd.";
    };
    netproxy.enableTunProxy = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Start sing-box (with its TUN interface) automatically inside netproxy. Toggleable live via `vm-proxy tun on|off`.";
    };
  };

  config = lib.mkMerge [
    {
      prefs.microvmIsolation.vms.netproxy = {
        description = lib.mkDefault "netproxy (sing-box TUN + WireGuard proxy gateway)";
        autostart = lib.mkDefault true;
        vcpu = lib.mkDefault 2;
        mem = lib.mkDefault 1024;
        hostOctet = lib.mkDefault 11;
        wgIp = lib.mkDefault "${cfg.wgProxy.subnetPrefix}.1";
        user = lib.mkDefault "root";
        isolated = lib.mkDefault false;
        wgRole = lib.mkDefault "server";
        useProxy = lib.mkDefault false;
      };
    }

    (lib.mkIf (cfg.enable && vmCfg.enable) {
      # -----------------------------------------------------------------------
      # netproxy: WireGuard gateway + sing-box TUN proxy (optional/toggleable)
      #   Replaces bare-metal root sing-box & clash-verge on host.
      #   - Accepts wg-proxy tunnels from client MicroVMs (and optionally host).
      #   - When sing-box is running (with TUN), captures all forwarded traffic transparently.
      #   - When sing-box is stopped, NAT-forwards wg-proxy traffic directly to the internet.
      # -----------------------------------------------------------------------
      microvm.vms.netproxy = {
        pkgs = guestPkgs;
        inherit (vmCfg) autostart;

        config = lib.mkMerge [
          (vmLib.mkBaseGuest {
            inherit vmCfg;
            extraShares = [
              {
                proto = "virtiofs";
                tag = "sing-box-cfg";
                source = "/etc/sing-box";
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
                image = "netproxy-var.img";
                label = "netproxy-var";
                mountPoint = "/var/lib/sing-box";
                size = 1024;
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

            # Expose WireGuard (51820/udp) and mixed HTTP/SOCKS5 proxy (7890); restrict SSH (22)
            # strictly to the host gateway so compromised client MicroVMs cannot reach netproxy's sshd.
            services.openssh.openFirewall = false;

            networking.firewall = {
              checkReversePath = "loose";
              filterForward = true;
              allowedTCPPorts = [ 7890 ];
              allowedUDPPorts = [ 7890 ] ++ lib.optional wgEnabled vmLib.wgPort;

              # Critical for sing-box `auto_redirect: true`:
              # sing-box redirects forwarded TCP/UDP flows from `wg-proxy` in prerouting (`redirect to :<ephemeral>`),
              # which delivers packets to the local `input` hook with `ct status dnat` (NOT `forward`).
              extraInputRules = ''
                ip saddr ${vmLib.gateway} tcp dport 22 accept comment "Allow host SSH to netproxy"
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
            networking.nftables.tables.wg-isolation = {
              family = "inet";
              content = ''
                chain prerouting {
                  type filter hook prerouting priority mangle - 10; policy accept;
                  iifname "wg-proxy" ip daddr ${vmCfg.wgIp} icmp type echo-request accept comment "Allow ping to wg-proxy gateway"
                  iifname "wg-proxy" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop comment "Block tunnel peers from private/LAN/Tailscale/netproxy before sing-box"
                  iifname "wg-proxy" ip6 daddr { fd00::/8, fe80::/10 } drop comment "Block tunnel peers from private IPv6 before sing-box"
                }
              '';
            };

            # Masquerade direct outbound traffic from wg-proxy (when sing-box TUN is stopped)
            # while preserving real peer source IPs into singtun*.
            networking.nftables.tables.wg-nat = {
              family = "ip";
              content = ''
                chain postrouting {
                  type nat hook postrouting priority srcnat; policy accept;
                  ip saddr ${vmLib.wgSubnet}.0/24 oifname != { "wg-proxy", "singtun*" } masquerade
                }
              '';
            };

            systemd.services.wg-proxy = lib.mkIf wgEnabled {
              description = "WireGuard proxy gateway server inside netproxy MicroVM";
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
                  listen-port ${toString vmLib.wgPort} \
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
              wantedBy = lib.mkForce (
                lib.optional cfg.netproxy.enableTunProxy "multi-user.target"
              );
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

      # Transparent localhost:7890 -> netproxy VM forwarder so existing host applications
      # configured for 127.0.0.1:7890 continue working without running sing-box/clash as root.
      systemd.sockets.netproxy-local-forward = lib.mkIf cfg.enableNetproxyLocalForward {
        description = "Localhost proxy socket forwarded to netproxy MicroVM";
        wantedBy = [ "sockets.target" ];
        socketConfig = {
          ListenStream = [
            "127.0.0.1:7890"
            "[::1]:7890"
          ];
          ReusePort = true;
        };
      };

      systemd.services.netproxy-local-forward = lib.mkIf cfg.enableNetproxyLocalForward {
        description = "Forward localhost:7890 to netproxy MicroVM";
        requires = [ "netproxy-local-forward.socket" ];
        after = [
          "netproxy-local-forward.socket"
          "microvm@netproxy.service"
        ];
        serviceConfig = {
          ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=5m ${vmCfg.ip}:7890";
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

      environment.systemPackages = [ (vmLib.vmCtl "netproxy") ];
    })
  ];
}
