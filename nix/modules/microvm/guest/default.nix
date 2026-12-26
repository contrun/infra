{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  subnet = cfg.subnetPrefix;
  gateway = "${subnet}.1";
  wgPort = cfg.wgProxy.port;
  wgKeyDir = cfg.wgProxy.keyDir;
  sshKeyDir = cfg.sshKeyDir;

  enabledVms = builtins.filter (vm: vm.enable) (builtins.attrValues cfg.vms);
  wgServerVms = builtins.filter (vm: vm.wgRole == "server") enabledVms;
  wgEnabled = cfg.wgProxy.enable && wgServerVms != [ ];

  guestPkgs = import inputs.nixpkgs {
    system = pkgs.stdenv.hostPlatform.system;
    config = config.nixpkgs.config;
    overlays = [ inputs.microvm.overlay ];
  };

  ownerUid = legacy.ownerUid;
  ownerHome = legacy.home;
  sshKeys = legacy.privilegedKeys ++ legacy.authorizedKeys;

  # Deterministic ext4-safe volume label (ext4 labels are limited to 16 bytes).
  mkVolumeLabel =
    name:
    if builtins.stringLength name <= 16 then
      name
    else
      "${builtins.substring 0 11 name}-${builtins.substring 0 4 (builtins.hashString "sha256" name)}";

  # WireGuard client NixOS guest module attached to any guest participating in wg-proxy.
  # Deduplicated via `key` so multi-role imports never duplicate shares or systemd units.
  wgProxyClientModule =
    vmCfg:
    let
      gatewayVm =
        if
          wgEnabled
          && vmCfg.wgRole == "client"
          && vmCfg.proxyGateway != null
          && (cfg.vms ? ${vmCfg.proxyGateway})
          && cfg.vms.${vmCfg.proxyGateway}.enable
          && cfg.vms.${vmCfg.proxyGateway}.wgRole == "server"
        then
          cfg.vms.${vmCfg.proxyGateway}
        else
          null;
      gatewayPort = if gatewayVm != null then gatewayVm.wgPort else wgPort;
    in
    { lib, pkgs, ... }:
    {
      key = "microvm-guest-wg-client:${vmCfg.name}";

      config = lib.mkIf (gatewayVm != null) {
        microvm.shares = [
          {
            proto = "virtiofs";
            tag = "wg-keys";
            source = "${wgKeyDir}/${vmCfg.name}";
            mountPoint = "/run/wg-proxy-keys";
            readOnly = true;
          }
        ];

        boot.kernel.sysctl = {
          "net.ipv4.conf.all.rp_filter" = 2;
          "net.ipv4.conf.default.rp_filter" = 2;
        };

        systemd.services.wg-proxy = {
          description = "Transparent WireGuard proxy tunnel to ${gatewayVm.name} MicroVM";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          wantedBy = lib.optional vmCfg.useProxy "multi-user.target";
          unitConfig.ConditionPathExists = [
            "/run/wg-proxy-keys/private.key"
            "/run/wg-proxy-keys/gateway.pub"
          ];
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
            ip address add ${vmCfg.wgIp}/24 dev wg-proxy
            wg set wg-proxy \
              private-key /run/wg-proxy-keys/private.key \
              fwmark 51820 \
              peer "$(cat /run/wg-proxy-keys/gateway.pub)" \
              endpoint "${gatewayVm.ip}:${toString gatewayPort}" \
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

        environment.systemPackages = [ pkgs.wireguard-tools ];
      };
    };

  # Base NixOS guest module shared by every MicroVM.
  # Guest-side options live under `options.guest.*` so role modules (`guiGuestModule`,
  # `netproxyGuestModule`, ...) and per-instance `guestConfig` can override both base
  # inputs (`guest.*`) and NixOS configuration (`services.*`, `environment.*`, ...)
  # uniformly via standard NixOS module composition (`imports` + `lib.mkDefault`).
  baseGuestModule =
    vmCfg:
    {
      config,
      lib,
      ...
    }:
    let
      gCfg = config.guest;
      isRootUser = vmCfg.user == "root";
      userHome = if isRootUser then "/root" else "/home/${vmCfg.user}";
      userGroup = if isRootUser then "root" else "users";
      homeMode = if isRootUser then "0700" else "0750";
    in
    {
      key = "microvm-guest-base:${vmCfg.name}";
      imports = [ (wgProxyClientModule vmCfg) ];

      options.guest = {
        timeZone = lib.mkOption {
          type = lib.types.str;
          default = "Asia/Shanghai";
          description = "Guest system time zone.";
        };

        dnsServers = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [
            "1.1.1.1"
            "9.9.9.9"
            "223.5.5.5"
          ];
          description = "Upstream DNS servers configured on the guest's `microbr0` interface.";
        };

        homeVolumeSize = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = "Optional persistent ext4 home volume size (in MiB) mounted at `/home/<user>` (or `/root`).";
        };

        writableStoreSize = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = "Optional persistent ext4 writable Nix store overlay size (in MiB) mounted at `/nix/.rw-store`.";
        };

        gpuHostmem = lib.mkOption {
          type = lib.types.str;
          default = "1G";
          description = "QEMU virtio-gpu-gl hostmem size for Venus Vulkan DMABUF allocations when `gpu = true`.";
        };
      };

      config = lib.mkMerge [
        {
          system.stateVersion = lib.trivial.release;
          networking.hostName = vmCfg.name;
          time.timeZone = lib.mkDefault gCfg.timeZone;

          microvm = {
            inherit (vmCfg) hypervisor vcpu mem;
            # Free-page reporting returns unused RAM to the host automatically.
            balloon = true;
            deflateOnOOM = true;
            vsock.cid = vmCfg.cid;
            vsock.ssh.enable = true;

            interfaces = [
              {
                type = "tap";
                id = vmCfg.tapId;
                inherit (vmCfg) mac;
                tap.vhost = vmCfg.hypervisor == "qemu";
              }
            ];

            shares = [
              {
                proto = "virtiofs";
                tag = "ro-store";
                source = "/nix/store";
                mountPoint = "/nix/.ro-store";
                readOnly = true;
              }
              {
                proto = "virtiofs";
                tag = "ssh-pub";
                source = "${sshKeyDir}/pub";
                mountPoint = "/run/microvm-ssh-pub";
                readOnly = true;
              }
            ];
          };

          # Predictable static IP on the isolated microbr0 subnet.
          systemd.network = {
            enable = true;
            networks."20-microvm" = {
              matchConfig.Type = "ether";
              address = [ "${vmCfg.ip}/24" ];
              routes = [
                {
                  Gateway = gateway;
                }
              ];
              dns = gCfg.dnsServers;
              networkConfig = {
                DHCP = "no";
                IPv6AcceptRA = false;
              };
            };
          };

          networking.useDHCP = false;
          networking.firewall.enable = lib.mkDefault true;

          # Lock down guest SSH: key-only, no root password, no agent forwarding.
          # Trust the host's ephemeral per-boot public key mounted read-only at /run/microvm-ssh-pub.
          services.openssh = {
            enable = true;
            authorizedKeysFiles = [ "/run/microvm-ssh-pub/authorized_keys" ];
            settings = {
              PasswordAuthentication = false;
              KbdInteractiveAuthentication = false;
              PermitRootLogin = "prohibit-password";
              AllowAgentForwarding = false;
              X11Forwarding = false;
            };
          };

          users.users = {
            root.openssh.authorizedKeys.keys = sshKeys;
          }
          // lib.optionalAttrs (!isRootUser) {
            ${vmCfg.user} = {
              isNormalUser = true;
              uid = ownerUid;
              group = "users";
              home = userHome;
              createHome = true;
              openssh.authorizedKeys.keys = sshKeys;
            };
          };

          # Avoid pointless Nix store optimisation warnings inside MicroVMs.
          nix.optimise.automatic = false;
        }

        (lib.mkIf (gCfg.homeVolumeSize != null) {
          microvm.volumes = [
            {
              image = "${vmCfg.name}-home.img";
              label = mkVolumeLabel "${vmCfg.name}-home";
              mountPoint = userHome;
              size = gCfg.homeVolumeSize;
            }
          ];

          # Ensure a mounted ext4 home volume root is owned by the login user (mkfs.ext4 defaults to root:root 0755).
          systemd.tmpfiles.rules = [
            "z ${userHome} ${homeMode} ${vmCfg.user} ${userGroup} -"
            "d ${userHome}/.cache ${homeMode} ${vmCfg.user} ${userGroup} -"
            "d ${userHome}/.config ${homeMode} ${vmCfg.user} ${userGroup} -"
          ];
        })

        (lib.mkIf (gCfg.writableStoreSize != null) {
          microvm = {
            writableStoreOverlay = "/nix/.rw-store";
            # Avoid DB conflict with persistent writable store overlay.
            registerClosure = false;
            volumes = [
              {
                image = "${vmCfg.name}-nix-rw.img";
                label = mkVolumeLabel "${vmCfg.name}-nix-rw";
                mountPoint = "/nix/.rw-store";
                size = gCfg.writableStoreSize;
              }
            ];
          };
        })

        (lib.mkIf vmCfg.gpu {
          # Real hardware-accelerated GPU inside headless systemd-managed MicroVMs:
          # QEMU q35 + egl-headless + virtio-gpu-gl (virgl OpenGL + Venus Vulkan + DMABUF blobs).
          microvm = {
            qemu.machine = "q35";
            graphics = {
              enable = true;
              backend = "headless";
              vulkan = "venus";
              hostmem = lib.mkDefault gCfg.gpuHostmem;
            };
          };
        })
      ];
    };
in
{
  imports = [
    ./fileshare.nix
    ./gui-apps.nix
    ./gui.nix
    ./netproxy.nix
    ./tailscale.nix
  ];

  # Expose base guest module and shared guest constants/helpers to role modules.
  config.prefs.microvmIsolation.lib = {
    inherit
      baseGuestModule
      wgProxyClientModule
      guestPkgs
      gateway
      subnet
      wgPort
      wgKeyDir
      wgEnabled
      wgServerVms
      sshKeyDir
      ownerUid
      ownerHome
      sshKeys
      mkVolumeLabel
      ;
  };
}
