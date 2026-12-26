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

  enabledVms = builtins.filter (vm: vm.enable) (builtins.attrValues cfg.vms);
  nonIsolatedTaps = map (vm: vm.tapId) (builtins.filter (vm: !vm.isolated) enabledVms);
  isolatedTaps = map (vm: vm.tapId) (builtins.filter (vm: vm.isolated) enabledVms);

  wgServerVms = builtins.filter (vm: vm.wgRole == "server") enabledVms;
  wgEnabled = wg.enable && wgServerVms != [ ];

  # Client VMs paired with an enabled wgRole="server" gateway.
  wgClientVms = builtins.filter (
    vm:
    vm.wgRole == "client"
    && vm.proxyGateway != null
    && (cfg.vms ? ${vm.proxyGateway})
    && cfg.vms.${vm.proxyGateway}.enable
    && cfg.vms.${vm.proxyGateway}.wgRole == "server"
  ) enabledVms;
  wgAllVmNames = map (vm: vm.name) (wgServerVms ++ wgClientVms);

  # Per-VM killswitch rules: block direct host-forwarded egress for any VM with proxyOnly = true
  # (L2 traffic to non-isolated gateway VMs on microbr0 is unaffected, so WireGuard still works).
  killswitchRules = lib.concatStringsSep "\n" (
    map (
      vm:
      ''iifname "microbr0" ip saddr ${vm.ip} drop comment "Killswitch: ${vm.name} must egress via WireGuard gateway"''
    ) (builtins.filter (vm: vm.proxyOnly) enabledVms)
  );

  clientsForServer =
    srv: builtins.filter (vm: vm.proxyGateway == srv.name) wgClientVms;

  hostWgServiceName = srvName: "wg-proxy-host-${srvName}";
in
{
  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # Dedicated bridge + L2-isolated TAP ports for MicroVMs, driven dynamically from `cfg.vms`.
        # VMs with `isolated = true` cannot communicate directly at L2/ARP/IP on microbr0.
        # Non-isolated gateway VMs (`isolated = false`, e.g. netproxy instances) remain reachable by
        # client VMs for WireGuard, while enforcing peer isolation inside each tunnel.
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

          networks."31-vm-non-isolated" = lib.mkIf (nonIsolatedTaps != [ ]) {
            matchConfig.Name = nonIsolatedTaps;
            networkConfig.Bridge = "microbr0";
            bridgeConfig.Isolated = false;
            linkConfig.RequiredForOnline = "no";
          };

          networks."32-vm-isolated" = lib.mkIf (isolatedTaps != [ ]) {
            matchConfig.Name = isolatedTaps;
            networkConfig.Bridge = "microbr0";
            bridgeConfig.Isolated = true;
            linkConfig.RequiredForOnline = "no";
          };
        };

        networking.extraHosts = lib.concatMapStringsSep "\n" (vm: "${vm.ip} ${vm.name}.vm") enabledVms;

        # NAT outbound traffic from microbr0 over whichever uplink (wlan0/eno2) is active.
        networking.nat = {
          enable = true;
          internalInterfaces = [ "microbr0" ];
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
      # Supports arbitrary numbers of WireGuard gateway instances (`wgRole = "server"`).
      # Each MicroVM only receives a read-only virtiofs mount of its own key subdirectory
      # containing its private key and its assigned gateway's public key — never any other VM's key.
      (lib.mkIf wgEnabled {
        systemd.tmpfiles.rules = [
          "d ${wg.keyDir} 0700 root root -"
        ];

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
          // builtins.listToAttrs (
            map (
              srv:
              let
                srvPort = srv.settings.wgPort or wg.port;
                hostTunnelIp = "${srv.wgSubnet}.2";
                otherHostUnits = map (o: "${hostWgServiceName o.name}.service") (
                  builtins.filter (o: o.name != srv.name) wgServerVms
                );
              in
              {
                name = hostWgServiceName srv.name;
                value = {
                  description = "Host transparent WireGuard tunnel to ${srv.name} MicroVM";
                  conflicts = otherHostUnits;
                  wants = [ "network-online.target" ];
                  requires = [
                    "microvm-wg-keys.service"
                    "microvm@${srv.name}.service"
                  ];
                  after = [
                    "network-online.target"
                    "microvm-wg-keys.service"
                    "microvm@${srv.name}.service"
                  ];
                  wantedBy = lib.optional (
                    wg.enableHostAutoStart && srv.name == wg.defaultGateway
                  ) "multi-user.target";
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
                    ip address add ${hostTunnelIp}/24 dev wg-proxy
                    wg set wg-proxy \
                      private-key "${wg.keyDir}/host-${srv.name}/private.key" \
                      fwmark 51820 \
                      peer "$(cat "${wg.keyDir}/host-${srv.name}/gateway.pub")" \
                      endpoint "${srv.ip}:${toString srvPort}" \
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
              }
            ) wgServerVms
          )
          // {
            microvm-wg-keys = {
              description = "Provision per-MicroVM WireGuard keys for wg-proxy";
              wantedBy = [ "multi-user.target" ];
              before = [
                "microvms.target"
              ]
              ++ map (srv: "${hostWgServiceName srv.name}.service") wgServerVms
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

                ${lib.concatMapStringsSep "\n" (
                  srv:
                  let
                    peerSpecs =
                      map (vm: {
                        keyName = vm.name;
                        wgIp = vm.wgIp;
                      }) (clientsForServer srv)
                      ++ [
                        {
                          keyName = "host-${srv.name}";
                          wgIp = "${srv.wgSubnet}.2";
                        }
                      ];
                  in
                  ''
                    ensure_keypair "${srv.name}"
                    SERVER_PUB="$(cat "$KEY_DIR/${srv.name}/public.key")"

                    PEERS_TMP="$KEY_DIR/${srv.name}/peers.conf.tmp"
                    : > "$PEERS_TMP"

                    ${lib.concatMapStringsSep "\n" (peer: ''
                      ensure_keypair "${peer.keyName}"
                      printf '%s\n' "$SERVER_PUB" > "$KEY_DIR/${peer.keyName}/gateway.pub"
                      chmod 0444 "$KEY_DIR/${peer.keyName}/gateway.pub"
                      cat >> "$PEERS_TMP" <<EOF
                      [Peer]
                      PublicKey = $(cat "$KEY_DIR/${peer.keyName}/public.key")
                      AllowedIPs = ${peer.wgIp}/32

                      EOF
                    '') peerSpecs}

                    chmod 0400 "$PEERS_TMP"
                    mv "$PEERS_TMP" "$KEY_DIR/${srv.name}/peers.conf"
                  ''
                ) wgServerVms}
              '';
            };
          };
      })
    ]
  );
}
