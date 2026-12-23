{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  subnet = cfg.subnetPrefix;
in
{
  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # Dedicated bridge + L2-isolated TAP ports for MicroVMs.
        # Untrusted VMs (fileshare, browser, aidev) set Isolated=true on the Linux bridge,
        # preventing direct L2/ARP/IP communication between them.
        # vm-netproxy is non-isolated so browser/aidev can reach its proxy port (7890),
        # while netproxy's guest firewall strictly permits only 7890 from the VM subnet.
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
          iifname "microbr0" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop comment "Block MicroVMs from LAN, Tailscale, and private IPv4"
          iifname "microbr0" ip6 daddr { fc00::/7, fe80::/10 } drop comment "Block MicroVMs from private IPv6"
          iifname { "virbr0", "podman*" } accept comment "Allow legacy libvirt/podman forwarding"
          oifname { "virbr0", "podman*" } accept comment "Allow return traffic to libvirt/podman"
        '';
      }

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
