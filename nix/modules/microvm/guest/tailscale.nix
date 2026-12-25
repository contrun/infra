{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  vmCfg = cfg.vms.tailscale;
  vmLib = cfg.lib;
  guestPkgs = vmLib.guestPkgs;

  # Host-side `tailscale` CLI proxy forwarding commands over ephemeral SSH into the
  # isolated tailscale MicroVM (preserves TTY for interactive `tailscale up` and clean
  # stdout for piped commands like `tailscale status --json | jq`).
  tailscaleCliProxy = pkgs.writeShellApplication {
    name = "tailscale";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      netcat
      coreutils
    ];
    text = ''
      ${vmLib.mkEnsureVmSnippet "tailscale" vmCfg.ip}
      remote_cmd="tailscale"
      if [ "$#" -gt 0 ]; then
        remote_cmd="$remote_cmd $(printf '%q ' "$@")"
      fi
      if [ -t 0 ] && [ -t 1 ]; then
        # shellcheck disable=SC2029
        exec ssh -t ${vmCfg.name}.vm "$remote_cmd"
      else
        # shellcheck disable=SC2029
        exec ssh ${vmCfg.name}.vm "$remote_cmd"
      fi
    '';
  };
in
{
  options.prefs.microvmIsolation.tailscale = {
    hostname = lib.mkOption {
      type = lib.types.str;
      default = "${config.networking.hostName}-vm";
      description = ''
        Tailscale hostname
      '';
    };

    dnsDomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "~ts.net" ];
      example = [
        "tailnet-name.ts.net"
        "~ts.net"
      ];
      description = ''
        MagicDNS search and routing domains configured on the host's microbr0 interface
        pointing to 100.100.100.100 (with DNSDefaultRoute=false so non-Tailscale DNS is untouched).
        Include your tailnet domain without a leading '~' to resolve bare peer hostnames.
      '';
    };

    extraRoutes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.20.0.0/16" ];
      description = "Additional IPv4 CIDR subnets (e.g. Tailscale subnet-router routes) routed from the host through the tailscale MicroVM.";
    };

    disableTaildrop = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Disable Taildrop file receiving inside the tailscale MicroVM to reduce attack surface.";
    };
  };

  config = lib.mkMerge [
    {
      prefs.microvmIsolation.vms.tailscale = {
        description = lib.mkDefault "tailscale (hardened Tailscale VPN gateway)";
        autostart = lib.mkDefault true;
        vcpu = lib.mkDefault 2;
        mem = lib.mkDefault 512;
        hostOctet = lib.mkDefault 12;
        user = lib.mkDefault "root";
        isolated = lib.mkDefault true;
        wgRole = lib.mkDefault "none";
        useProxy = lib.mkDefault false;
      };
    }

    (lib.mkIf (cfg.enable && vmCfg.enable) {
      # -----------------------------------------------------------------------
      # tailscale: Hardened Cloud-Hypervisor MicroVM isolating root `tailscaled`
      #   - Removes `tailscaled`, `tailscale0` trusted interface, and UDP 41641
      #     from the bare-metal host.
      #   - Host accesses the Tailscale network (100.64.0.0/10 + MagicDNS 100.100.100.100)
      #     outbound via microbr0 -> 10.177.0.12 -> masqueraded tailscale0.
      #   - Unsolicited inbound connections from Tailscale peers cannot reach the host,
      #     and other MicroVMs remain blocked from Tailscale by both L2 port isolation
      #     and host/guest nftables rules.
      # -----------------------------------------------------------------------
      microvm.vms.tailscale = {
        pkgs = guestPkgs;
        inherit (vmCfg) autostart;

        config = lib.mkMerge [
          (vmLib.mkBaseGuest {
            inherit vmCfg;
            extraVolumes = [
              {
                image = "tailscale-var.img";
                label = "tailscale-var";
                mountPoint = "/var/lib/tailscale";
                size = 256;
              }
            ];
          })
          {
            networking.nftables.enable = true;

            services.tailscale = {
              enable = true;
              useRoutingFeatures = "both";
              openFirewall = true;
              disableTaildrop = cfg.tailscale.disableTaildrop;
              extraSetFlags = [ "--hostname" cfg.tailscale.hostname ];
            };

            # Ensure guest systemd-networkd leaves tailscale0 unmanaged (mkBaseGuest uses
            # systemd.network.enable rather than networking.useNetworkd).
            systemd.network.networks."50-tailscale" = {
              matchConfig.Name = "tailscale0";
              linkConfig = {
                Unmanaged = true;
                ActivationPolicy = "manual";
              };
            };

            # Defense-in-depth systemd sandboxing for tailscaled inside the MicroVM.
            systemd.services.tailscaled.serviceConfig = {
              ProtectHome = true;
              PrivateTmp = true;
              ProtectKernelModules = true;
              ProtectControlGroups = true;
              LockPersonality = true;
            };

            # Restrict SSH strictly to the host gateway (10.177.0.1) so neither other VMs
            # nor Tailscale peers can reach the VM's sshd.
            services.openssh.openFirewall = false;

            networking.firewall = {
              enable = true;
              checkReversePath = "loose";
              filterForward = true;

              extraInputRules = ''
                ip saddr ${vmLib.gateway} tcp dport 22 accept comment "Allow host SSH to tailscale VM"
              '';

              # Forward ONLY host-originated outbound traffic into tailscale0 (including
              # MagicDNS queries to 100.100.100.100) and stateful return packets back to host.
              extraForwardRules = ''
                ip saddr ${vmLib.gateway} oifname "tailscale0" accept comment "Allow host outbound to Tailscale network and MagicDNS"
                iifname "tailscale0" ip daddr ${vmLib.gateway} ct state established,related accept comment "Allow Tailscale replies back to host"
              '';
            };

            # Masquerade host traffic leaving tailscale0 to this VM's Tailscale IP so remote
            # Tailscale peers and Quad100 MagicDNS route replies back cleanly.
            # NOTE: Do NOT name this table `ts-nat` (or `ts-filter`), as tailscaled's startup
            # cleanup explicitly deletes tables with those reserved names.
            networking.nftables.tables.host-tailscale-nat = {
              family = "ip";
              content = ''
                chain postrouting {
                  type nat hook postrouting priority srcnat; policy accept;
                  ip saddr ${vmLib.gateway} oifname "tailscale0" masquerade
                }
              '';
            };

            environment.systemPackages = with guestPkgs; [
              tailscale
              iproute2
              nftables
            ];
          }
        ];
      };

      # Disable bare-metal Tailscale daemon on the host so all Tailscale traffic terminates
      # strictly inside the MicroVM (and avoid colliding with the host `tailscale` proxy CLI).
      prefs.legacy.enableTailScale = lib.mkDefault false;
      services.tailscale.enable = lib.mkForce false;

      # Route Tailscale CGNAT (100.64.0.0/10, including MagicDNS 100.100.100.100) and any
      # configured subnet routes from the host through the tailscale MicroVM.
      # Unreachable route for Tailscale ULA IPv6 ensures instant IPv4 fallback on dual-stack uplinks.
      systemd.network.networks."30-microbr0" = {
        dns = [ "100.100.100.100" ];
        domains = cfg.tailscale.dnsDomains;
        networkConfig.DNSDefaultRoute = false;
        routes = [
          {
            Destination = "100.64.0.0/10";
            Gateway = vmCfg.ip;
          }
          {
            Destination = "fd7a:115c:a1e0::/48";
            Type = "unreachable";
          }
        ]
        ++ map (cidr: {
          Destination = cidr;
          Gateway = vmCfg.ip;
        }) cfg.tailscale.extraRoutes;
      };

      environment.systemPackages = [
        (vmLib.vmCtl "tailscale")
        tailscaleCliProxy
      ];
    })
  ];
}
