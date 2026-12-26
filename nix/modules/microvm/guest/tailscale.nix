{
  config,
  lib,
  pkgs,
  ...
}:

let
  hostCfg = config.prefs.microvmIsolation;
  hostName = config.networking.hostName;
  vmLib = hostCfg.lib;

  enabledTailscaleVms = builtins.filter (vm: vm.enable && vm.tailscale.enable) (
    builtins.attrValues hostCfg.vms
  );
  hostRoutingVms = builtins.filter (vm: vm.tailscale.routeHostTraffic) enabledTailscaleVms;
  cliNames = map (vm: vm.tailscale.cliName) enabledTailscaleVms;

  # Reusable Tailscale NixOS guest module composing `baseGuestModule`:
  # layers hardened `tailscaled`, host-only forwarding, and NAT masquerading.
  tailscaleGuestModule =
    vmCfg:
    let
      ts = vmCfg.tailscale;
    in
    { lib, pkgs, ... }:
    {
      key = "microvm-guest-tailscale:${vmCfg.name}";
      imports = [ (vmLib.baseGuestModule vmCfg) ];

      microvm.volumes = [
        {
          image = if vmCfg.name == "tailscale" then "tailscale-var.img" else "${vmCfg.name}-tailscale.img";
          label = vmLib.mkVolumeLabel (
            if vmCfg.name == "tailscale" then "tailscale-var" else "${vmCfg.name}-ts"
          );
          mountPoint = "/var/lib/tailscale";
          size = ts.varVolumeSize;
        }
      ];

      networking.nftables.enable = true;

      services.tailscale = {
        enable = true;
        useRoutingFeatures = "both";
        openFirewall = true;
        disableTaildrop = ts.disableTaildrop;
        extraSetFlags = [
          "--hostname"
          ts.hostname
        ];
      };

      # Ensure guest systemd-networkd leaves tailscale0 unmanaged (`baseGuestModule` uses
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
      services.openssh.openFirewall = lib.mkDefault false;

      networking.firewall = {
        enable = lib.mkDefault true;
        checkReversePath = lib.mkDefault "loose";
        filterForward = lib.mkDefault true;

        extraInputRules = ''
          ip saddr ${vmLib.gateway} tcp dport 22 accept comment "Allow host SSH to ${vmCfg.name} VM"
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

      environment.systemPackages = with pkgs; [
        tailscale
        iproute2
        nftables
      ];
    };
in
{
  options.prefs.microvmIsolation = {
    tailscale = {
      hostname = lib.mkOption {
        type = lib.types.str;
        default = "${hostName}-vm";
        description = "Default Tailscale machine hostname for the primary `tailscale` MicroVM. Override per instance via `vms.<name>.tailscale.hostname`.";
      };

      dnsDomains = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "~ts.net" ];
        example = [
          "tailnet-name.ts.net"
          "~ts.net"
        ];
        description = ''
          Default MagicDNS search and routing domains configured on the host's microbr0 interface
          pointing to 100.100.100.100 (with DNSDefaultRoute=false so non-Tailscale DNS is untouched).
          Override per instance via `vms.<name>.tailscale.dnsDomains`.
        '';
      };

      extraRoutes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "10.20.0.0/16" ];
        description = "Additional IPv4 CIDR subnets (e.g. Tailscale subnet-router routes) routed from the host through the default `tailscale` MicroVM. Override per instance via `vms.<name>.tailscale.extraRoutes`.";
      };

      disableTaildrop = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Disable Taildrop file receiving inside `tailscale` MicroVMs to reduce attack surface.";
      };
    };

    # Extend `vms.<name>` with typed, discoverable `tailscale.*` role options.
    # Multiple instances can connect to separate tailnets (at most one may set
    # `tailscale.routeHostTraffic = true` for the host's 100.64.0.0/10 route).
    vms = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          let
            isDefault = name == "tailscale";
          in
          {
            options.tailscale = {
              enable = lib.mkEnableOption "hardened Tailscale VPN gateway role";

              hostname = lib.mkOption {
                type = lib.types.str;
                default = if isDefault then hostCfg.tailscale.hostname else "${hostName}-${name}";
                description = "Tailscale node hostname set via `tailscale set --hostname`.";
              };

              routeHostTraffic = lib.mkOption {
                type = lib.types.bool;
                default = isDefault;
                description = "Route host Tailscale CGNAT (`100.64.0.0/10`) and MagicDNS (`100.100.100.100`) traffic through this MicroVM (at most one enabled instance may set true).";
              };

              dnsDomains = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = if isDefault then hostCfg.tailscale.dnsDomains else [ ];
                description = "MagicDNS search and routing domains configured on host `microbr0` when `routeHostTraffic = true`.";
              };

              extraRoutes = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = if isDefault then hostCfg.tailscale.extraRoutes else [ ];
                description = "Additional IPv4 CIDR subnets routed from the host through this MicroVM.";
              };

              disableTaildrop = lib.mkOption {
                type = lib.types.bool;
                default = hostCfg.tailscale.disableTaildrop;
                description = "Disable Taildrop file receiving inside this MicroVM.";
              };

              cliName = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Host CLI wrapper binary name forwarding `tailscale` subcommands into this MicroVM.";
              };

              varVolumeSize = lib.mkOption {
                type = lib.types.ints.positive;
                default = 256;
                description = "Persistent ext4 volume size (in MiB) mounted at `/var/lib/tailscale`.";
              };
            };

            config = lib.mkIf config.tailscale.enable {
              roles = [ "tailscale" ];
              description = lib.mkDefault "tailscale (hardened Tailscale VPN gateway)";
              autostart = lib.mkDefault true;
              vcpu = lib.mkDefault 2;
              mem = lib.mkDefault 512;
              user = lib.mkDefault "root";
              isolated = lib.mkDefault true;
              wgRole = lib.mkDefault "none";
              useProxy = lib.mkDefault false;
              guestConfig = tailscaleGuestModule config;
            };
          }
        )
      );
    };
  };

  config = lib.mkMerge [
    {
      prefs.microvmIsolation.lib.tailscaleGuestModule = tailscaleGuestModule;
      # Default single `tailscale` instance.
      prefs.microvmIsolation.vms.tailscale.tailscale.enable = lib.mkDefault true;
    }

    (lib.mkIf hostCfg.enable (
      let
        primaryTsVm = if hostRoutingVms == [ ] then null else builtins.head hostRoutingVms;
        mkCliProxy =
          vmCfg:
          pkgs.writeShellApplication {
            name = vmCfg.tailscale.cliName;
            runtimeInputs = with pkgs; [
              systemd
              openssh
              coreutils
            ];
            text = ''
              ${vmLib.mkEnsureVmSnippet vmCfg.name}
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
      lib.mkMerge [
        {
          assertions = [
            {
              assertion = builtins.length hostRoutingVms <= 1;
              message = "prefs.microvmIsolation.vms: at most one enabled tailscale instance may set tailscale.routeHostTraffic = true (found: ${
                lib.concatMapStringsSep ", " (vm: vm.name) hostRoutingVms
              }).";
            }
            {
              assertion = builtins.length cliNames == builtins.length (lib.unique cliNames);
              message = "prefs.microvmIsolation.vms: duplicate tailscale.cliName detected across enabled tailscale instances.";
            }
          ];

          systemd.network.networks."30-microbr0".routes = lib.concatMap (
            vm:
            map (cidr: {
              Destination = cidr;
              Gateway = vm.ip;
            }) vm.tailscale.extraRoutes
          ) enabledTailscaleVms;

          environment.systemPackages = lib.concatMap (vm: [ (mkCliProxy vm) ]) enabledTailscaleVms;
        }

        (lib.mkIf (primaryTsVm != null) {
          # Disable bare-metal Tailscale daemon on the host so all Tailscale traffic terminates
          # strictly inside the MicroVM (and avoid colliding with the host `tailscale` proxy CLI).
          prefs.legacy.enableTailScale = lib.mkDefault false;
          services.tailscale.enable = lib.mkForce false;

          # Route Tailscale CGNAT (100.64.0.0/10, including MagicDNS 100.100.100.100) from the
          # host through the primary tailscale MicroVM. Unreachable route for Tailscale ULA IPv6
          # ensures instant IPv4 fallback on dual-stack uplinks.
          systemd.network.networks."30-microbr0" = {
            dns = [ "100.100.100.100" ];
            domains = primaryTsVm.tailscale.dnsDomains;
            networkConfig.DNSDefaultRoute = false;
            routes = [
              {
                Destination = "100.64.0.0/10";
                Gateway = primaryTsVm.ip;
              }
              {
                Destination = "fd7a:115c:a1e0::/48";
                Type = "unreachable";
              }
            ];
          };
        })
      ]
    ))
  ];
}
