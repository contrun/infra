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
  gateway = "${subnet}.1";
  wgSubnet = cfg.wgProxy.subnetPrefix;
  wgPort = cfg.wgProxy.port;
  wgKeyDir = cfg.wgProxy.keyDir;
  sshKeyDir = cfg.sshKeyDir;

  enabledVms = builtins.filter (vm: vm.enable) (builtins.attrValues cfg.vms);
  wgServerVms = builtins.filter (vm: vm.wgRole == "server") enabledVms;
  wgServerVm = if wgServerVms == [ ] then null else builtins.head wgServerVms;
  wgEnabled = cfg.wgProxy.enable && wgServerVm != null;

  guestPkgs = import inputs.nixpkgs {
    system = pkgs.stdenv.hostPlatform.system;
    config = config.nixpkgs.config;
    overlays = [ inputs.microvm.overlay ];
  };

  ownerUid = prefs.ownerUid or 1000;
  ownerHome = prefs.home or "/home/e";
  sshKeys = (prefs.privilegedKeys or [ ]) ++ (prefs.authorizedKeys or [ ]);
  dnsServers = [
    "1.1.1.1"
    "9.9.9.9"
    "223.5.5.5"
  ];

  cjkFonts = with guestPkgs; [
    noto-fonts
    noto-fonts-cjk-sans
    noto-fonts-color-emoji
    jetbrains-mono
    dejavu_fonts
  ];

  # Shared guest baseline builder used by individual guest modules under nix/modules/microvm/guest/.
  mkBaseGuest =
    {
      vmCfg,
      hypervisor ? "cloud-hypervisor",
      gpuHostmem ? "1G",
      tapId ? "vm-${vmCfg.name}",
      extraShares ? [ ],
      extraVolumes ? [ ],
    }:
    {
      system.stateVersion = lib.trivial.release;
      networking.hostName = vmCfg.name;
      time.timeZone = "Asia/Shanghai";

      microvm = {
        inherit hypervisor;
        inherit (vmCfg) vcpu mem;
        # Free-page reporting returns unused RAM to the host automatically.
        balloon = true;
        deflateOnOOM = true;
        vsock.cid = vmCfg.cid;
        vsock.ssh.enable = true;

        interfaces = [
          {
            type = "tap";
            id = tapId;
            inherit (vmCfg) mac;
            tap.vhost = hypervisor == "qemu";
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
        ]
        ++ extraShares;

        volumes = extraVolumes;
      }
      // lib.optionalAttrs vmCfg.gpu {
        # Real hardware-accelerated GPU inside headless systemd-managed MicroVMs:
        # QEMU q35 + egl-headless + virtio-gpu-gl (virgl OpenGL + Venus Vulkan + DMABUF blobs).
        qemu.machine = "q35";
        graphics = {
          enable = true;
          backend = "headless";
          vulkan = "venus";
          hostmem = gpuHostmem;
        };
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
          dns = dnsServers;
          networkConfig = {
            DHCP = "no";
            IPv6AcceptRA = false;
          };
        };
      };

      networking.useDHCP = false;
      networking.firewall.enable = true;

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

      users.users.root.openssh.authorizedKeys.keys = sshKeys;

      # Avoid pointless Nix store optimisation warnings inside MicroVMs.
      nix.optimise.automatic = false;
    };

  # WireGuard client module attached to any guest participating in wg-proxy.
  # Starting `wg-proxy.service` routes 0.0.0.0/0 transparently through the wgRole="server" VM
  # (while keeping local 10.177.0.0/24 host SSH untouched via suppress_prefixlength 0).
  # Stopping `wg-proxy.service` reverts instantly to direct NAT (unless proxyOnly killswitch is set).
  mkWgProxyClient =
    vmCfg:
    lib.optionalAttrs (wgEnabled && vmCfg.wgRole == "client") {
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
        description = "Transparent WireGuard proxy tunnel to ${wgServerVm.name} MicroVM";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        wantedBy = lib.optional vmCfg.useProxy "multi-user.target";
        unitConfig.ConditionPathExists = [
          "/run/wg-proxy-keys/private.key"
          "/run/wg-proxy-keys/netproxy.pub"
        ];
        path = [
          guestPkgs.iproute2
          guestPkgs.wireguard-tools
          guestPkgs.coreutils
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
            peer "$(cat /run/wg-proxy-keys/netproxy.pub)" \
            endpoint "${wgServerVm.ip}:${toString wgPort}" \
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

      environment.systemPackages = [ guestPkgs.wireguard-tools ];
    };
in
{
  # Expose guest builders and shared guest constants to per-guest modules.
  config.prefs.microvmIsolation.lib = {
    inherit
      guestPkgs
      gateway
      subnet
      wgSubnet
      wgPort
      wgKeyDir
      wgEnabled
      wgServerVm
      sshKeyDir
      ownerUid
      ownerHome
      sshKeys
      cjkFonts
      mkBaseGuest
      mkWgProxyClient
      ;
  };
}
