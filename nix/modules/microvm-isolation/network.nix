{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  subnet = cfg.subnetPrefix;
  wg = cfg.wgProxy;
  wgEnabled = wg.enable && cfg.vms.netproxy.enable;

  # All non-netproxy VMs that participate in wg-proxy as WireGuard peers.
  wgClientVmNames = builtins.filter (
    name: name != "netproxy" && cfg.vms.${name}.enable
  ) (builtins.attrNames cfg.vms);

  wgAllVmNames = lib.optional cfg.vms.netproxy.enable "netproxy" ++ wgClientVmNames;

  # Per-VM killswitch rules: block direct host-forwarded egress for any VM with proxyOnly = true
  # (L2 traffic to netproxy on microbr0 is unaffected, so WireGuard to netproxy still works).
  killswitchRules = lib.concatStringsSep "\n" (
    map (
      name:
      ''iifname "microbr0" ip saddr ${cfg.vms.${name}.ip} drop comment "Killswitch: ${name} must egress via netproxy WireGuard"''
    ) (builtins.filter (name: cfg.vms.${name}.proxyOnly) wgClientVmNames)
  );

  wgPeerSpecs =
    map (name: {
      inherit name;
      wgIp = cfg.vms.${name}.wgIp;
    }) wgClientVmNames
    ++ [
      {
        name = "host";
        wgIp = wg.hostIp;
      }
    ];
in
{
  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # Dedicated bridge + L2-isolated TAP ports for MicroVMs.
        # Untrusted VMs (fileshare, browser, aidev) set Isolated=true on the Linux bridge,
        # preventing direct L2/ARP/IP communication between them.
        # vm-netproxy is non-isolated so client VMs can reach its WireGuard port (51820)
        # and optional mixed proxy port (7890), while netproxy's guest firewall strictly
        # enforces peer isolation inside the tunnel as well.
        systemd.network = {
          netdevs."30-microbr0" = {
            netdevConfig = {
              Kind = "bridge";
              Name = "microbr0";
            };
          };

          networks."30-microbr0" = {
            matchConfig.Name = "microbr0";
            address = [ "${subnet}.1/24" ];
            networkConfig = {
              ConfigureWithoutCarrier = true;
              IPMasquerade = "no";
            };
            linkConfig.RequiredForOnline = "no";
          };

          networks."31-vm-netproxy" = {
            matchConfig.Name = "vm-netproxy";
            networkConfig.Bridge = "microbr0";
            bridgeConfig.Isolated = false;
            linkConfig.RequiredForOnline = "no";
          };

          networks."32-vm-isolated" = {
            matchConfig.Name = [
              "vm-fileshare"
              "vm-browser"
              "vm-aidev"
            ];
            networkConfig.Bridge = "microbr0";
            bridgeConfig.Isolated = true;
            linkConfig.RequiredForOnline = "no";
          };
        };

        networking.extraHosts = ''
          ${cfg.vms.fileshare.ip} fileshare.vm
          ${cfg.vms.netproxy.ip} netproxy.vm
          ${cfg.vms.browser.ip} browser.vm
          ${cfg.vms.aidev.ip} aidev.vm
        '';

        # NAT outbound traffic from microbr0 over whichever uplink (wlan0/eno2) is active.
        networking.nat = {
          enable = true;
          internalInterfaces = [ "microbr0" ];
          forwardPorts = lib.optionals (cfg.exposeFileshareToLan && cfg.vms.fileshare.enable) [
            {
              sourcePort = 445;
              proto = "tcp";
              destination = "${cfg.vms.fileshare.ip}:445";
            }
          ];
        };

        # Forward-allow rules (nftables inet nixos-fw):
        # - Ordered via lib.mkBefore so explicit drops execute BEFORE networking.nat's
        #   `iifname { "microbr0" } accept` rule.
        # - Blocks MicroVMs from reaching RFC1918 LANs, Tailscale CGNAT (100.64.0.0/10),
        #   link-local, and private IPv6 ranges; public internet traffic proceeds to NAT.
        networking.firewall.extraForwardRules = lib.mkBefore ''
          ${killswitchRules}
          iifname "microbr0" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop comment "Block MicroVMs from LAN, Tailscale, and private IPv4"
          iifname "microbr0" ip6 daddr { fc00::/7, fe80::/10 } drop comment "Block MicroVMs from private IPv6"
          iifname { "virbr0", "podman*" } accept comment "Allow legacy libvirt/podman forwarding"
          oifname { "virbr0", "podman*" } accept comment "Allow return traffic to libvirt/podman"
        '';
      }

      # Host-side automatic per-MicroVM WireGuard key provisioning (strictly outside /nix/store).
      # Each MicroVM only receives a read-only virtiofs mount of its own key subdirectory
      # containing its private key and netproxy's public key — never any other VM's key.
      (lib.mkIf wgEnabled {
        systemd.tmpfiles.rules = [
          "d ${wg.keyDir} 0700 root root -"
        ];

        # Provision per-VM WireGuard keys and ensure every wg-proxy VM's virtiofsd
        # waits for key provisioning before starting.
        systemd.services =
          builtins.listToAttrs (
            map (name: {
              name = "microvm-virtiofsd@${name}";
              value = {
                wants = [ "microvm-wg-keys.service" ];
                after = [ "microvm-wg-keys.service" ];
              };
            }) wgAllVmNames
          )
          // {
            microvm-wg-keys = {
              description = "Provision per-MicroVM WireGuard keys for wg-proxy";
              wantedBy = [ "multi-user.target" ];
              before = [
                "microvms.target"
                "wg-proxy-host.service"
              ]
              ++ map (name: "microvm@${name}.service") wgAllVmNames
              ++ map (name: "microvm-virtiofsd@${name}.service") wgAllVmNames;
              path = [
                pkgs.coreutils
                pkgs.wireguard-tools
              ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                UMask = "0077";
              };
              script = ''
                set -euo pipefail
                KEY_DIR="${wg.keyDir}"
                install -d -m 0700 "$KEY_DIR"

                ensure_keypair() {
                  local dir="$KEY_DIR/$1"
                  install -d -m 0700 "$dir"
                  if [ ! -s "$dir/private.key" ]; then
                    wg genkey > "$dir/private.key"
                    chmod 0400 "$dir/private.key"
                  fi
                  wg pubkey < "$dir/private.key" > "$dir/public.key"
                  chmod 0444 "$dir/public.key"
                }

                ensure_keypair netproxy
                NETPROXY_PUB="$(cat "$KEY_DIR/netproxy/public.key")"

                PEERS_TMP="$KEY_DIR/netproxy/peers.conf.tmp"
                : > "$PEERS_TMP"

                ${lib.concatMapStringsSep "\n" (peer: ''
                  ensure_keypair "${peer.name}"
                  printf '%s\n' "$NETPROXY_PUB" > "$KEY_DIR/${peer.name}/netproxy.pub"
                  chmod 0444 "$KEY_DIR/${peer.name}/netproxy.pub"
                  cat >> "$PEERS_TMP" <<EOF
                  [Peer]
                  PublicKey = $(cat "$KEY_DIR/${peer.name}/public.key")
                  AllowedIPs = ${peer.wgIp}/32

                  EOF
                '') wgPeerSpecs}

                chmod 0400 "$PEERS_TMP"
                mv "$PEERS_TMP" "$KEY_DIR/netproxy/peers.conf"
              '';
            };

            # Optional host-side transparent WireGuard tunnel to netproxy.
            # Off by default; toggle cleanly via `vm-proxy on host` / `vm-proxy off host`.
            wg-proxy-host = {
              description = "Host transparent WireGuard tunnel to netproxy MicroVM";
              wants = [ "network-online.target" ];
              requires = [
                "microvm-wg-keys.service"
                "microvm@netproxy.service"
              ];
              after = [
                "network-online.target"
                "microvm-wg-keys.service"
                "microvm@netproxy.service"
              ];
              wantedBy = lib.optional wg.enableHostAutoStart "multi-user.target";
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
                ip address add ${wg.hostIp}/24 dev wg-proxy
                wg set wg-proxy \
                  private-key "${wg.keyDir}/host/private.key" \
                  fwmark 51820 \
                  peer "$(cat "${wg.keyDir}/host/netproxy.pub")" \
                  endpoint "${cfg.vms.netproxy.ip}:${toString wg.port}" \
                  allowed-ips 0.0.0.0/0 \
                  persistent-keepalive 25
                ip link set mtu 1420 up dev wg-proxy
                ip route replace default dev wg-proxy table 51820
                ip rule del table main suppress_prefixlength 0 priority 90 2>/dev/null || true
                ip rule del not fwmark 51820 table 51820 priority 100 2>/dev/null || true
                ip rule add table main suppress_prefixlength 0 priority 90
                ip rule add not fwmark 51820 table 51820 priority 100
              '';
              preStop = ''
                ip rule del table main suppress_prefixlength 0 priority 90 2>/dev/null || true
                ip rule del not fwmark 51820 table 51820 priority 100 2>/dev/null || true
                ip route flush table 51820 2>/dev/null || true
                ip link del dev wg-proxy 2>/dev/null || true
              '';
            };
          };
      })

      # Transparent localhost:7890 -> netproxy VM forwarder so existing host applications
      # configured for 127.0.0.1:7890 continue working without running sing-box/clash as root.
      (lib.mkIf (cfg.enableNetproxyLocalForward && cfg.vms.netproxy.enable) {
        systemd.sockets.netproxy-local-forward = {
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

        systemd.services.netproxy-local-forward = {
          description = "Forward localhost:7890 to netproxy MicroVM";
          requires = [ "netproxy-local-forward.socket" ];
          after = [
            "netproxy-local-forward.socket"
            "microvm@netproxy.service"
          ];
          serviceConfig = {
            ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=5m ${cfg.vms.netproxy.ip}:7890";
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
      })
    ]
  );
}
