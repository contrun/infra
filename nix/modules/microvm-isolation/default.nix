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

  mkVmOption =
    {
      description,
      defaultAutostart ? false,
      defaultVcpu,
      defaultMem,
      defaultHostOctet,
    }:
    {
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

    disableAutoLogin = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Remove greetd passwordless initial_session auto-login on the host.";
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
      netproxy = mkVmOption {
        description = "netproxy (sing-box proxy/TLS isolation)";
        defaultAutostart = true;
        defaultVcpu = 2;
        defaultMem = 1024;
        defaultHostOctet = 11;
      };
      fileshare = mkVmOption {
        description = "fileshare (Samba SMB3 / vsftpd isolation)";
        defaultAutostart = false;
        defaultVcpu = 2;
        defaultMem = 1024;
        defaultHostOctet = 10;
      };
      browser = mkVmOption {
        description = "browser (untrusted web browsing via waypipe)";
        defaultAutostart = false;
        defaultVcpu = 4;
        defaultMem = 4096;
        defaultHostOctet = 20;
      };
      aidev = mkVmOption {
        description = "aidev (AI coding agents & untrusted repo isolation)";
        defaultAutostart = false;
        defaultVcpu = 6;
        defaultMem = 8192;
        defaultHostOctet = 30;
      };
    };
  };

  config = {
    # Only activate the microvm host service when either legacy prefs.enableMicrovmHost
    # or this NixOS module is enabled (so non-microvm hosts remain unaffected).
    microvm.host.enable = lib.mkDefault ((prefs.enableMicrovmHost or false) || cfg.enable);

    microvm.vms = lib.mkIf cfg.enable enabledIsolatedVms;
  };
}
