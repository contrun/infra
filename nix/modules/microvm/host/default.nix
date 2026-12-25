{
  config,
  inputs,
  lib,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  subnet = cfg.subnetPrefix;
  wgSubnet = cfg.wgProxy.subnetPrefix;

  allVmNames = builtins.attrNames cfg.vms;
  enabledVmNames = builtins.filter (name: cfg.vms.${name}.enable) allVmNames;
  enabledVms = map (name: cfg.vms.${name}) enabledVmNames;

  wgServerVms = builtins.filter (vm: vm.wgRole == "server") enabledVms;

  # Submodule defining the common schema for every MicroVM module under nix/modules/microvm/guest/.
  vmSubmodule = lib.types.submodule (
    { name, config, ... }:
    {
      options = {
        name = lib.mkOption {
          type = lib.types.str;
          default = name;
          description = "Name of the MicroVM.";
        };
        description = lib.mkOption {
          type = lib.types.str;
          default = name;
          description = "Human-readable description of the MicroVM.";
        };
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Enable this MicroVM.";
        };
        autostart = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Start this MicroVM automatically on boot.";
        };
        vcpu = lib.mkOption {
          type = lib.types.ints.positive;
          default = 2;
          description = "Number of vCPUs allocated to this MicroVM.";
        };
        mem = lib.mkOption {
          type = lib.types.ints.positive;
          default = 1024;
          description = "RAM ceiling (in MiB) allocated to this MicroVM (with free-page ballooning enabled).";
        };
        hostOctet = lib.mkOption {
          type = lib.types.ints.between 2 254;
          description = "Last IPv4 octet on microbr0 (also derives default ip, wgIp, mac, and cid).";
        };
        ip = lib.mkOption {
          type = lib.types.str;
          default = "${subnet}.${toString config.hostOctet}";
          defaultText = lib.literalExpression ''"''${subnet}.''${toString hostOctet}"'';
          description = "Static IPv4 address of this MicroVM on microbr0.";
        };
        wgIp = lib.mkOption {
          type = lib.types.str;
          default = "${wgSubnet}.${toString config.hostOctet}";
          defaultText = lib.literalExpression ''"''${wgSubnet}.''${toString hostOctet}"'';
          description = "Static IPv4 address of this MicroVM inside the wg-proxy WireGuard tunnel.";
        };
        mac = lib.mkOption {
          type = lib.types.str;
          default =
            let
              octetHex =
                lib.toLower (lib.fixedWidthString 2 "0" (lib.toHexString config.hostOctet));
            in
            "02:00:00:17:70:${octetHex}";
          description = "Deterministic locally-administered MAC address on microbr0.";
        };
        cid = lib.mkOption {
          type = lib.types.ints.positive;
          default = config.hostOctet;
          description = "AF_VSOCK guest CID.";
        };
        user = lib.mkOption {
          type = lib.types.str;
          default = "user";
          description = "Default login / SSH user for this MicroVM.";
        };
        gpu = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Whether this MicroVM uses host GPU acceleration (provisions host Mesa shader cache directory).";
        };
        isolated = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Enable L2 bridge port isolation (`bridgeConfig.Isolated = true`) on microbr0.";
        };
        wgRole = lib.mkOption {
          type = lib.types.enum [
            "client"
            "server"
            "none"
          ];
          default = "client";
          description = "Role of this MicroVM in the wg-proxy WireGuard mesh.";
        };
        useProxy = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Auto-start wg-proxy on boot inside this MicroVM to route all traffic through the WireGuard gateway. Toggleable live via `vm-proxy on|off <vm>`.";
        };
        proxyOnly = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Enforce a host-level killswitch blocking direct internet egress from this MicroVM so it can only reach the internet via the WireGuard gateway.";
        };
        dependsOn = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Other MicroVM names that must be enabled (validated at build time) and started before this MicroVM (enforced via systemd wants/after).";
        };
      };
    }
  );

  # Cycle detection over enabled VMs' `dependsOn` graph.
  hasCycleFrom =
    visited: name:
    if builtins.elem name visited then
      true
    else if !(cfg.vms ? ${name}) || !cfg.vms.${name}.enable then
      false
    else
      builtins.any (dep: hasCycleFrom (visited ++ [ name ]) dep) cfg.vms.${name}.dependsOn;

  assertUnique =
    field:
    let
      vals = map (vm: vm.${field}) enabledVms;
    in
    {
      assertion = builtins.length vals == builtins.length (lib.unique vals);
      message = "prefs.microvmIsolation.vms: duplicate '${field}' detected across enabled MicroVMs.";
    };
in
{
  imports = [ inputs.microvm.nixosModules.host ];

  options.prefs.microvmIsolation = {
    enable = lib.mkEnableOption "host hardening and compartmentalized MicroVM isolation";

    hardenHost = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Apply host-level security hardening (firewall, SSH lockdown, sysctl hardening).";
    };

    disableLegacyHostDaemons = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Disable high-risk root daemons on the bare-metal host (Samba, NFS, vsftpd, Waydroid, cups-browsed) in favor of isolated MicroVMs.";
    };

    dropPrivilegedUserGroups = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Remove root-equivalent groups (disk, docker) from the primary desktop user.";
    };

    subnetPrefix = lib.mkOption {
      type = lib.types.str;
      default = "10.177.0";
      description = "IPv4 /24 prefix for the dedicated microbr0 bridge.";
    };

    sshKeyDir = lib.mkOption {
      type = lib.types.path;
      default = "/run/microvm-ssh";
      description = "Ephemeral tmpfs directory on the host storing the per-boot host-to-MicroVM SSH keypair (only `<sshKeyDir>/pub` is mounted read-only into guests).";
    };

    wgProxy = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable WireGuard-based per-MicroVM transparent proxy routing through the wgRole='server' MicroVM.";
      };
      subnetPrefix = lib.mkOption {
        type = lib.types.str;
        default = "10.178.0";
        description = "IPv4 /24 prefix for the wg-proxy WireGuard tunnel between MicroVMs and gateway.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 51820;
        description = "UDP listen port for wg-proxy inside the WireGuard gateway MicroVM.";
      };
      keyDir = lib.mkOption {
        type = lib.types.path;
        default = "/var/lib/microvms-wg";
        description = "Host directory storing auto-generated per-MicroVM WireGuard keypairs (outside /nix/store).";
      };
      hostIp = lib.mkOption {
        type = lib.types.str;
        default = "${wgSubnet}.2";
        defaultText = lib.literalExpression ''"''${config.prefs.microvmIsolation.wgProxy.subnetPrefix}.2"'';
        description = "Optional WireGuard tunnel IP for the host itself (used when toggling `vm-proxy on host`).";
      };
      enableHostAutoStart = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Auto-start wg-proxy on the host at boot (routes all host internet traffic through the proxy gateway). Disabled by default; toggle anytime via `vm-proxy on|off host`.";
      };
    };

    vms = lib.mkOption {
      type = lib.types.attrsOf vmSubmodule;
      default = { };
      description = "Registry of compartmentalized MicroVMs. Each guest module under `nix/modules/microvm/guest/` registers itself here.";
    };

    lib = lib.mkOption {
      internal = true;
      type = lib.types.attrsOf lib.types.raw;
      default = { };
      description = "Internal helper functions shared across `nix/modules/microvm/{host,guest}/*.nix` modules.";
    };
  };

  config = lib.mkMerge [
    {
      # Only activate the microvm host service when microvmIsolation is enabled
      # (so non-microvm hosts remain unaffected even though the host module is imported).
      microvm.host.enable = lib.mkDefault cfg.enable;

      # Validate VM dependency graph, uniqueness, and WireGuard server topology at build time.
      assertions = lib.optionals cfg.enable (
        [
          {
            assertion = builtins.length wgServerVms <= 1;
            message = "prefs.microvmIsolation.vms: at most one enabled MicroVM may set wgRole = \"server\" (found: ${lib.concatMapStringsSep ", " (vm: vm.name) wgServerVms}).";
          }
          (assertUnique "ip")
          (assertUnique "wgIp")
          (assertUnique "cid")
          (assertUnique "mac")
        ]
        ++ lib.concatMap (
          vm:
          [
            {
              assertion = !(hasCycleFrom [ ] vm.name);
              message = "prefs.microvmIsolation.vms.${vm.name}: cyclic dependency detected in dependsOn (${lib.concatStringsSep ", " vm.dependsOn}).";
            }
          ]
          ++ map (dep: {
            assertion = (cfg.vms ? ${dep}) && cfg.vms.${dep}.enable;
            message = "prefs.microvmIsolation.vms.${vm.name} depends on MicroVM '${dep}', which is missing or disabled. Either enable '${dep}', remove '${dep}' from dependsOn (e.g. set useProxy = false), or disable '${vm.name}'.";
          }) vm.dependsOn
        ) enabledVms
      );

      # Per-VM host systemd service integration:
      # - Orders every VM after its `dependsOn` dependencies (wants + after: starting a VM
      #   automatically starts its dependencies first, while restarting a dependency like
      #   netproxy won't tear down running desktop VMs).
      # - Provisions writable Mesa shader caches for GPU-enabled VMs.
      systemd.services = lib.mkIf cfg.enable (
        builtins.listToAttrs (
          map (
            vm:
            let
              depUnits = map (dep: "microvm@${dep}.service") vm.dependsOn;
            in
            {
              name = "microvm@${vm.name}";
              value =
                lib.optionalAttrs (depUnits != [ ]) {
                  wants = depUnits;
                  after = depUnits;
                }
                // lib.optionalAttrs vm.gpu {
                  serviceConfig = {
                    CacheDirectory = "microvm-${vm.name}";
                    Environment = [
                      "XDG_CACHE_HOME=/var/cache/microvm-${vm.name}"
                      "MESA_SHADER_CACHE_DIR=/var/cache/microvm-${vm.name}/mesa"
                    ];
                  };
                };
            }
          ) (builtins.filter (vm: vm.gpu || vm.dependsOn != [ ]) enabledVms)
        )
      );
    }

    # Allow the host `microvm` user (running QEMU egl-headless / virglrenderer / Venus)
    # to access host DRM render nodes (/dev/dri/renderD128). Guarded at the top level so
    # non-microvm hosts never materialize an empty `users.users.microvm` entry.
    (lib.mkIf (cfg.enable && builtins.any (vm: vm.gpu) enabledVms) {
      users.users.microvm.extraGroups = [
        "render"
        "video"
      ];
    })
  ];
}
