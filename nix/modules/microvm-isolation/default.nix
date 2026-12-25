{
  config,
  inputs,
  lib,
  pkgs,
  prefs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  subnet = cfg.subnetPrefix;
  wgSubnet = cfg.wgProxy.subnetPrefix;

  mkVmOption =
    {
      name,
      description,
      defaultAutostart ? false,
      defaultVcpu,
      defaultMem,
      defaultHostOctet,
      defaultUser ? "user",
      defaultUseProxy ? false,
      defaultProxyOnly ? false,
    }:
    {
      name = lib.mkOption {
        type = lib.types.str;
        default = name;
        description = "Name of the MicroVM.";
      };
      user = lib.mkOption {
        type = lib.types.str;
        default = defaultUser;
        description = "Default login / SSH user for the ${description} MicroVM.";
      };
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable the ${description} MicroVM.";
      };
      autostart = lib.mkOption {
        type = lib.types.bool;
        default = defaultAutostart;
        description = "Start the ${description} MicroVM automatically on boot.";
      };
      vcpu = lib.mkOption {
        type = lib.types.ints.positive;
        default = defaultVcpu;
        description = "Number of vCPUs allocated to the ${description} MicroVM.";
      };
      mem = lib.mkOption {
        type = lib.types.ints.positive;
        default = defaultMem;
        description = "RAM ceiling (in MiB) allocated to the ${description} MicroVM (with free-page ballooning enabled).";
      };
      ip = lib.mkOption {
        type = lib.types.str;
        default = "${subnet}.${toString defaultHostOctet}";
        defaultText = lib.literalExpression ''"\${config.prefs.microvmIsolation.subnetPrefix}.${toString defaultHostOctet}"'';
        description = "Static IPv4 address of the ${description} MicroVM on microbr0.";
      };
      wgIp = lib.mkOption {
        type = lib.types.str;
        default = "${wgSubnet}.${toString defaultHostOctet}";
        defaultText = lib.literalExpression ''"\${config.prefs.microvmIsolation.wgProxy.subnetPrefix}.${toString defaultHostOctet}"'';
        description = "Static IPv4 address of the ${description} MicroVM inside the wg-proxy WireGuard tunnel.";
      };
      useProxy = lib.mkOption {
        type = lib.types.bool;
        default = defaultUseProxy;
        description = "Auto-start wg-proxy on boot inside the ${description} MicroVM to route all traffic through netproxy. Toggleable at runtime via `vm-proxy on|off <vm>`.";
      };
      proxyOnly = lib.mkOption {
        type = lib.types.bool;
        default = defaultProxyOnly;
        description = "Enforce a host-level killswitch blocking direct internet egress from this MicroVM so it can only reach the internet via netproxy's WireGuard tunnel.";
      };
    };

  allIsolatedVms = import ../../microvms.nix {
    inherit (inputs) microvm self nixpkgs;
    system = pkgs.stdenv.hostPlatform.system;
    inherit prefs;
    nixpkgsConfig = config.nixpkgs.config;
    isolationCfg = cfg;
  };

  enabledIsolatedVms = lib.filterAttrs (
    name: _: (cfg.vms ? ${name}) && cfg.vms.${name}.enable
  ) allIsolatedVms;
in
{
  imports = lib.optional (!(prefs.enableMicrovmHost or false)) inputs.microvm.nixosModules.host;

  options.prefs.microvmIsolation = {
    enable = lib.mkEnableOption "host hardening and compartmentalized MicroVM isolation (netproxy, fileshare, browser, aidev)";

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
        description = "Enable WireGuard-based per-MicroVM transparent proxy routing through the netproxy MicroVM.";
      };
      subnetPrefix = lib.mkOption {
        type = lib.types.str;
        default = "10.178.0";
        description = "IPv4 /24 prefix for the wg-proxy WireGuard tunnel between MicroVMs and netproxy.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 51820;
        description = "UDP listen port for wg-proxy inside the netproxy MicroVM.";
      };
      keyDir = lib.mkOption {
        type = lib.types.path;
        default = "/var/lib/microvms-wg";
        description = "Host directory storing auto-generated per-MicroVM WireGuard keypairs (outside /nix/store).";
      };
      hostIp = lib.mkOption {
        type = lib.types.str;
        default = "${wgSubnet}.2";
        defaultText = lib.literalExpression ''"\${config.prefs.microvmIsolation.wgProxy.subnetPrefix}.2"'';
        description = "Optional WireGuard tunnel IP for the host itself (used when toggling `vm-proxy on host`).";
      };
      enableHostAutoStart = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Auto-start wg-proxy on the host at boot (routes all host internet traffic through netproxy). Disabled by default; toggle anytime via `vm-proxy on|off host`.";
      };
    };

    enableNetproxyLocalForward = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Forward host 127.0.0.1:7890 and [::1]:7890 to netproxy MicroVM via sandboxed systemd-socket-proxyd.";
    };

    exposeFileshareToLan = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Forward SMB (445/tcp) from host LAN interface into the fileshare MicroVM. Disabled by default for laptop safety.";
    };

    vms = {
      netproxy =
        (mkVmOption {
          name = "netproxy";
          description = "netproxy (sing-box TUN + WireGuard proxy gateway)";
          defaultAutostart = true;
          defaultVcpu = 2;
          defaultMem = 1024;
          defaultHostOctet = 11;
          defaultUser = "root";
          defaultUseProxy = false;
        })
        // {
          wgIp = lib.mkOption {
            type = lib.types.str;
            default = "${wgSubnet}.1";
            defaultText = lib.literalExpression ''"\${config.prefs.microvmIsolation.wgProxy.subnetPrefix}.1"'';
            description = "WireGuard gateway IP of the netproxy MicroVM inside wg-proxy.";
          };
          enableTunProxy = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Start sing-box (with its TUN interface) automatically inside netproxy. Toggleable live via `vm-proxy tun on|off`.";
          };
        };
      fileshare = mkVmOption {
        name = "fileshare";
        description = "fileshare (Samba SMB3 / vsftpd isolation)";
        defaultAutostart = false;
        defaultVcpu = 2;
        defaultMem = 1024;
        defaultHostOctet = 10;
        defaultUser = "share";
        defaultUseProxy = false;
      };
      browser = mkVmOption {
        name = "browser";
        description = "browser (untrusted web browsing via waypipe)";
        defaultAutostart = false;
        defaultVcpu = 6;
        defaultMem = 6144;
        defaultHostOctet = 20;
        defaultUser = "user";
        defaultUseProxy = true;
      };
      aidev = mkVmOption {
        name = "aidev";
        description = "aidev (AI coding agents & untrusted repo isolation)";
        defaultAutostart = false;
        defaultVcpu = 6;
        defaultMem = 8192;
        defaultHostOctet = 30;
        defaultUser = "dev";
        defaultUseProxy = true;
      };
    };
  };

  config = {
    # Only activate the microvm host service when either legacy prefs.enableMicrovmHost
    # or this NixOS module is enabled (so non-microvm hosts remain unaffected).
    microvm.host.enable = lib.mkDefault ((prefs.enableMicrovmHost or false) || cfg.enable);

    # Allow the host `microvm` user (running QEMU egl-headless / virglrenderer / Venus)
    # to access host DRM render nodes (/dev/dri/renderD128).
    users.users.microvm.extraGroups = lib.mkIf cfg.enable [
      "render"
      "video"
    ];

    # Give GPU-enabled MicroVM host services a writable shader cache directory
    # (instead of the `microvm` system user's read-only /var/empty home).
    systemd.services = lib.mkIf cfg.enable (
      builtins.listToAttrs (
        map (name: {
          name = "microvm@${name}";
          value = {
            serviceConfig = {
              CacheDirectory = "microvm-${name}";
              Environment = [
                "XDG_CACHE_HOME=/var/cache/microvm-${name}"
                "MESA_SHADER_CACHE_DIR=/var/cache/microvm-${name}/mesa"
              ];
            };
          };
        }) (builtins.filter (name: cfg.vms.${name}.enable) [ "browser" "aidev" ])
      )
    );

    microvm.vms = lib.mkIf cfg.enable enabledIsolatedVms;
  };
}
