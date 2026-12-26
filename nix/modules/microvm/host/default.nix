{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  vmLib = cfg.lib;
  subnet = cfg.subnetPrefix;
  wgSubnetPrefix = cfg.wgProxy.subnetPrefix;

  allVmNames = lib.sort (a: b: a < b) (builtins.attrNames cfg.vms);
  enabledVmNames = builtins.filter (name: cfg.vms.${name}.enable) allVmNames;
  enabledVms = map (name: cfg.vms.${name}) enabledVmNames;

  wgServerVms = builtins.filter (vm: vm.wgRole == "server") enabledVms;
  wgClientVms = builtins.filter (vm: vm.wgRole == "client") enabledVms;
  wgActiveVms = wgServerVms ++ wgClientVms;

  # Deterministic build-time hostOctet allocator (range 10..249) using SHA-256 + linear probing.
  # - Any VM with an explicit `hostOctet != null` reserves its octet first.
  # - Primary role instances (where `name` matches one of its enabled `roles`) are allocated
  #   before secondary instances so adding a new instance never displaces primary IPs on a
  #   hash collision.
  hexCharToInt =
    c:
    {
      "0" = 0;
      "1" = 1;
      "2" = 2;
      "3" = 3;
      "4" = 4;
      "5" = 5;
      "6" = 6;
      "7" = 7;
      "8" = 8;
      "9" = 9;
      "a" = 10;
      "b" = 11;
      "c" = 12;
      "d" = 13;
      "e" = 14;
      "f" = 15;
    }
    .${c};

  hashToOctet =
    name:
    let
      h = builtins.hashString "sha256" name;
      n =
        (hexCharToInt (builtins.substring 0 1 h)) * 4096
        + (hexCharToInt (builtins.substring 1 1 h)) * 256
        + (hexCharToInt (builtins.substring 2 1 h)) * 16
        + (hexCharToInt (builtins.substring 3 1 h));
    in
    10 + (lib.mod n 240);

  probeOctet =
    used: candidate: tries:
    if tries <= 0 then
      builtins.throw "prefs.microvmIsolation.vms: exhausted available IPv4 host octets (10..249)."
    else if builtins.elem candidate used then
      probeOctet used (10 + (lib.mod (candidate - 10 + 1) 240)) (tries - 1)
    else
      candidate;

  allocationOrder =
    let
      isPrimary = name: builtins.elem name cfg.vms.${name}.roles;
      primaries = builtins.filter isPrimary allVmNames;
      secondaries = builtins.filter (name: !(isPrimary name)) allVmNames;
    in
    primaries ++ secondaries;

  allocatedOctets =
    let
      explicitUsed = builtins.filter (x: x != null) (map (name: cfg.vms.${name}.hostOctet) allVmNames);
      step =
        acc: name:
        let
          explicit = cfg.vms.${name}.hostOctet;
        in
        if explicit != null then
          {
            map = acc.map // {
              ${name} = explicit;
            };
            used = acc.used;
          }
        else
          let
            chosen = probeOctet acc.used (hashToOctet name) 240;
          in
          {
            map = acc.map // {
              ${name} = chosen;
            };
            used = acc.used ++ [ chosen ];
          };
    in
    (builtins.foldl' step {
      map = { };
      used = explicitUsed;
    } allocationOrder).map;

  # Linux IFNAMSIZ limit is 15 characters; preserve `vm-<name>` when it fits and fall back
  # to a deterministic truncated + hashed name for longer instance names.
  mkTapId =
    name:
    let
      plain = "vm-${name}";
    in
    if builtins.stringLength plain <= 15 then
      plain
    else
      "vm-${builtins.substring 0 7 name}-${builtins.substring 0 4 (builtins.hashString "sha256" name)}";

  # Monoidal integer type: explicit user overrides win by priority, while tied-priority
  # role defaults (e.g. composing two roles on one VM) merge cleanly via `max`.
  maxPositiveInt = lib.types.ints.positive // {
    merge = _loc: defs: lib.foldl' lib.max 1 (map (d: d.value) defs);
  };

  # Base submodule for every MicroVM instance.
  # Individual guest modules under `nix/modules/microvm/guest/` extend `options.prefs.microvmIsolation.vms`
  # with their own typed role options (e.g. `netproxy.*`, `tailscale.*`, `gui.*`, `fileshare.*`)
  # and compose their guest NixOS modules into `guestConfig` (`deferredModule`).
  baseVmSubmodule = lib.types.submodule (
    { name, config, ... }:
    let
      resolvedOctet = allocatedOctets.${name};
      gatewayVm =
        if
          config.wgRole == "client" && config.proxyGateway != null && (cfg.vms ? ${config.proxyGateway})
        then
          cfg.vms.${config.proxyGateway}
        else
          null;
    in
    {
      options = {
        name = lib.mkOption {
          type = lib.types.str;
          default = name;
          description = "Unique instance name of the MicroVM.";
        };
        description = lib.mkOption {
          type = lib.types.separatedString "; ";
          default = name;
          description = "Human-readable description of the MicroVM.";
        };
        roles = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Enabled role names attached to this MicroVM (populated automatically by each enabled role module).";
        };
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Enable this MicroVM instance.";
        };
        autostart = lib.mkOption {
          type = lib.types.boolByOr;
          default = false;
          description = "Start this MicroVM automatically on boot.";
        };
        vcpu = lib.mkOption {
          type = maxPositiveInt;
          default = 2;
          description = "Number of vCPUs allocated to this MicroVM.";
        };
        mem = lib.mkOption {
          type = maxPositiveInt;
          default = 1024;
          description = "RAM ceiling (in MiB) allocated to this MicroVM (with free-page ballooning enabled).";
        };
        hostOctet = lib.mkOption {
          type = lib.types.nullOr (lib.types.ints.between 3 254);
          default = null;
          description = "Optional explicit last IPv4 octet on microbr0. When null (recommended), dynamically and deterministically allocated at Nix build time from the instance name.";
        };
        octet = lib.mkOption {
          type = lib.types.ints.between 3 254;
          default = resolvedOctet;
          readOnly = true;
          description = "Resolved unique build-time IPv4 octet (3..254) used to derive ip, wgIp, mac, and cid.";
        };
        ip = lib.mkOption {
          type = lib.types.str;
          default = "${subnet}.${toString config.octet}";
          defaultText = lib.literalExpression ''"''${subnet}.''${toString config.octet}"'';
          description = "Static IPv4 address of this MicroVM on microbr0.";
        };
        tapId = lib.mkOption {
          type = lib.types.str;
          default = mkTapId name;
          description = "Host TAP interface name on microbr0 (automatically bounded to Linux's 15-character IFNAMSIZ limit).";
        };
        mac = lib.mkOption {
          type = lib.types.str;
          default =
            let
              octetHex = lib.toLower (lib.fixedWidthString 2 "0" (lib.toHexString config.octet));
            in
            "02:00:00:17:70:${octetHex}";
          description = "Deterministic locally-administered MAC address on microbr0.";
        };
        cid = lib.mkOption {
          type = lib.types.ints.positive;
          default = config.octet;
          description = "AF_VSOCK guest CID.";
        };
        user = lib.mkOption {
          type = lib.types.str;
          default = "user";
          description = "Default login / SSH user for this MicroVM.";
        };
        gpu = lib.mkOption {
          type = lib.types.boolByOr;
          default = false;
          description = "Whether this MicroVM uses host GPU acceleration (provisions host Mesa shader cache directory).";
        };
        hypervisor = lib.mkOption {
          type = lib.types.enum [
            "cloud-hypervisor"
            "qemu"
            "crosvm"
            "kvmtool"
          ];
          default = "cloud-hypervisor";
          description = "Hypervisor running this MicroVM (determines VSOCK SSH transport: vsock-mux for cloud-hypervisor, native AF_VSOCK for qemu/crosvm/kvmtool).";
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
        wgPort = lib.mkOption {
          type = lib.types.port;
          default = cfg.wgProxy.port;
          description = "UDP listen port for wg-proxy when `wgRole = \"server\"`.";
        };
        proxyGateway = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = if config.wgRole == "client" then cfg.wgProxy.defaultGateway else null;
          description = "Name of the wgRole='server' MicroVM instance that this client routes through (defaults to `wgProxy.defaultGateway`).";
        };
        wgSubnet = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default =
            if config.wgRole == "server" then
              "${wgSubnetPrefix}.${toString config.octet}"
            else if gatewayVm != null then
              gatewayVm.wgSubnet
            else
              null;
          description = "IPv4 /24 prefix (e.g. `10.178.<serverOctet>`) for this VM's wg-proxy WireGuard tunnel.";
        };
        wgIp = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default =
            if config.wgRole == "server" && config.wgSubnet != null then
              "${config.wgSubnet}.1"
            else if config.wgRole == "client" && config.wgSubnet != null then
              "${config.wgSubnet}.${toString config.octet}"
            else
              null;
          description = "Static IPv4 address of this MicroVM inside its wg-proxy WireGuard tunnel.";
        };
        useProxy = lib.mkOption {
          type = lib.types.boolByOr;
          default = false;
          description = "Auto-start wg-proxy on boot inside this MicroVM to route all traffic through `proxyGateway`. Toggleable live via `vm-proxy on|off <vm>`.";
        };
        proxyOnly = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Enforce a host-level killswitch blocking direct internet egress from this MicroVM so it can only reach the internet via its WireGuard gateway.";
        };
        dependsOn = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = lib.optional (
            cfg.wgProxy.enable
            && config.wgRole == "client"
            && (config.useProxy || config.proxyOnly)
            && config.proxyGateway != null
          ) config.proxyGateway;
          description = "Other MicroVM instance names that must be enabled (validated at build time) and started before this MicroVM (enforced via systemd wants/after).";
        };
        guestConfig = lib.mkOption {
          type = lib.types.deferredModule;
          default = { };
          description = "Guest NixOS module(s) merged into `microvm.vms.<name>.config` (populated by enabled role modules and freely extended per instance or per host).";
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
    field: vms:
    let
      vals = builtins.filter (v: v != null) (map (vm: vm.${field}) vms);
    in
    {
      assertion = builtins.length vals == builtins.length (lib.unique vals);
      message = "prefs.microvmIsolation.vms: duplicate '${field}' detected across enabled MicroVMs.";
    };
in
{
  imports = [
    inputs.microvm.nixosModules.host
    ./hardening.nix
    ./launchers.nix
    ./network.nix
  ];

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
        description = "Enable WireGuard-based per-MicroVM transparent proxy routing through wgRole='server' MicroVMs.";
      };
      subnetPrefix = lib.mkOption {
        type = lib.types.str;
        default = "10.178";
        description = "IPv4 /16 prefix for per-gateway wg-proxy WireGuard tunnels (`<subnetPrefix>.<serverOctet>.0/24`).";
      };
      defaultGateway = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default =
          if (cfg.vms ? netproxy) && cfg.vms.netproxy.enable && cfg.vms.netproxy.wgRole == "server" then
            "netproxy"
          else if wgServerVms != [ ] then
            (builtins.head wgServerVms).name
          else
            null;
        description = "Default wgRole='server' MicroVM instance used by client MicroVMs and `vm-proxy ... host` when no gateway is specified.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 51820;
        description = "Default UDP listen port for wg-proxy inside WireGuard gateway MicroVMs.";
      };
      keyDir = lib.mkOption {
        type = lib.types.path;
        default = "/var/lib/microvms-wg";
        description = "Host directory storing auto-generated per-MicroVM WireGuard keypairs (outside /nix/store).";
      };
      enableHostAutoStart = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Auto-start wg-proxy on the host at boot (routes all host internet traffic through `defaultGateway`). Disabled by default; toggle anytime via `vm-proxy on|off host [gateway]`.";
      };
    };

    vms = lib.mkOption {
      type = lib.types.attrsOf baseVmSubmodule;
      default = { };
      description = ''
        Registry of compartmentalized MicroVM instances.
        Each guest module under `nix/modules/microvm/guest/` extends this submodule with its own
        typed role options (e.g. `netproxy.enable`, `tailscale.enable`, `gui.enable`,
        `fileshare.enable`), which can be instantiated multiple times or composed.
      '';
    };

    lib = lib.mkOption {
      internal = true;
      type = lib.types.lazyAttrsOf lib.types.raw;
      default = { };
      description = "Internal helper functions and guest classes shared across `nix/modules/microvm/{host,guest}/*.nix` modules.";
    };
  };

  config = lib.mkMerge [
    {
      # Only activate the microvm host service when microvmIsolation is enabled
      # (so non-microvm hosts remain unaffected even though the host module is imported).
      microvm.host.enable = lib.mkDefault cfg.enable;

      # Validate dependency graph, uniqueness, and WireGuard gateway assignments at build time.
      assertions = lib.optionals cfg.enable (
        [
          (assertUnique "octet" enabledVms)
          (assertUnique "ip" enabledVms)
          (assertUnique "tapId" enabledVms)
          (assertUnique "cid" enabledVms)
          (assertUnique "mac" enabledVms)
          (assertUnique "wgIp" wgActiveVms)
        ]
        ++ lib.concatMap (
          vm:
          [
            {
              assertion = !(hasCycleFrom [ ] vm.name);
              message = "prefs.microvmIsolation.vms.${vm.name}: cyclic dependency detected in dependsOn (${lib.concatStringsSep ", " vm.dependsOn}).";
            }
            {
              assertion =
                !(cfg.wgProxy.enable && vm.wgRole == "client" && (vm.useProxy || vm.proxyOnly))
                || (
                  vm.proxyGateway != null
                  && (cfg.vms ? ${vm.proxyGateway})
                  && cfg.vms.${vm.proxyGateway}.enable
                  && cfg.vms.${vm.proxyGateway}.wgRole == "server"
                );
              message = "prefs.microvmIsolation.vms.${vm.name}: proxyGateway '${toString vm.proxyGateway}' must reference an enabled MicroVM with wgRole = \"server\".";
            }
          ]
          ++ map (dep: {
            assertion = (cfg.vms ? ${dep}) && cfg.vms.${dep}.enable;
            message = "prefs.microvmIsolation.vms.${vm.name} depends on MicroVM '${dep}', which is missing or disabled. Either enable '${dep}', remove '${dep}' from dependsOn (e.g. set useProxy = false), or disable '${vm.name}'.";
          }) vm.dependsOn
        ) enabledVms
      );

      # Instantiate every enabled MicroVM by composing `baseGuestModule` with its
      # merged `guestConfig` (`deferredModule`). Because `baseGuestModule` carries a
      # per-VM module `key`, diamond imports across composed roles are deduplicated automatically.
      microvm.vms = lib.mkIf cfg.enable (
        builtins.listToAttrs (
          map (vm: {
            name = vm.name;
            value = {
              pkgs = vmLib.guestPkgs;
              inherit (vm) autostart;
              config = {
                imports = [
                  (vmLib.baseGuestModule vm)
                  vm.guestConfig
                ];
              };
            };
          }) enabledVms
        )
      );

      # Per-VM host systemd service integration:
      # - Orders every VM after its `dependsOn` dependencies (wants + after: starting a VM
      #   automatically starts its dependencies first, while restarting a dependency like
      #   netproxy won't tear down running desktop VMs).
      # - Provisions writable Mesa shader caches for GPU-enabled VMs.
      # - Grants group `kvm` read/write access to cloud-hypervisor's `notify.vsock` socket
      #   so non-root host users in `kvm` can SSH via `vsock-mux/` without sudo.
      systemd.services = lib.mkIf cfg.enable (
        builtins.listToAttrs (
          map
            (
              vm:
              let
                depUnits = map (dep: "microvm@${dep}.service") vm.dependsOn;
                isChv = vm.hypervisor == "cloud-hypervisor";
                svcConfig =
                  lib.optionalAttrs vm.gpu {
                    CacheDirectory = "microvm-${vm.name}";
                    Environment = [
                      "XDG_CACHE_HOME=/var/cache/microvm-${vm.name}"
                      "MESA_SHADER_CACHE_DIR=/var/cache/microvm-${vm.name}/mesa"
                    ];
                  }
                  // lib.optionalAttrs isChv {
                    ExecStartPost = [
                      "+${pkgs.coreutils}/bin/chmod g+rw /var/lib/microvms/${vm.name}/notify.vsock"
                    ];
                  };
              in
              {
                name = "microvm@${vm.name}";
                value =
                  lib.optionalAttrs (depUnits != [ ]) {
                    wants = depUnits;
                    after = depUnits;
                  }
                  // lib.optionalAttrs (svcConfig != { }) {
                    serviceConfig = svcConfig;
                  };
              }
            )
            (
              builtins.filter (
                vm: vm.gpu || vm.dependsOn != [ ] || vm.hypervisor == "cloud-hypervisor"
              ) enabledVms
            )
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
