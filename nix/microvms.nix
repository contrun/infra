{
  self,
  microvm,
  nixpkgs,
  system,
  prefs ? { },
  nixpkgsConfig ? {
    allowUnfree = true;
  },
  isolationCfg ? { },
}:
let
  pkgs = import nixpkgs {
    inherit system;
    config = nixpkgsConfig;
    overlays = [ microvm.overlay ];
  };
  lib = pkgs.lib;

  subnet = isolationCfg.subnetPrefix or "10.177.0";
  gateway = "${subnet}.1";
  vmsCfg = isolationCfg.vms or { };
  wgCfg = isolationCfg.wgProxy or { };

  wgEnabled = wgCfg.enable or true;
  wgSubnet = wgCfg.subnetPrefix or "10.178.0";
  wgPort = wgCfg.port or 51820;
  wgKeyDir = wgCfg.keyDir or "/var/lib/microvms-wg";
  sshKeyDir = isolationCfg.sshKeyDir or "/run/microvm-ssh";

  vmOpt =
    name: field: default:
    (vmsCfg.${name} or { }).${field} or default;

  netproxyIp = vmOpt "netproxy" "ip" "${subnet}.11";
  netproxyWgIp = vmOpt "netproxy" "wgIp" "${wgSubnet}.1";
  dnsServers = [
    "1.1.1.1"
    "9.9.9.9"
    "223.5.5.5"
  ];

  ownerUid = prefs.ownerUid or 1000;
  ownerHome = prefs.home or "/home/e";
  sshKeys = (prefs.privilegedKeys or [ ]) ++ (prefs.authorizedKeys or [ ]);

  # WireGuard client module attached to each non-netproxy MicroVM.
  # Starting `wg-proxy.service` routes 0.0.0.0/0 transparently through netproxy (while keeping
  # local 10.177.0.0/24 host SSH untouched via suppress_prefixlength 0).
  # Stopping `wg-proxy.service` reverts instantly to direct NAT (unless host proxyOnly killswitch is set).
  mkWgProxyClient =
    {
      name,
      wgIp,
      autoStart,
    }:
    lib.optionalAttrs wgEnabled {
      microvm.shares = [
        {
          proto = "virtiofs";
          tag = "wg-keys";
          source = "${wgKeyDir}/${name}";
          mountPoint = "/run/wg-proxy-keys";
          readOnly = true;
        }
      ];

      boot.kernel.sysctl = {
        "net.ipv4.conf.all.rp_filter" = 2;
        "net.ipv4.conf.default.rp_filter" = 2;
      };

      systemd.services.wg-proxy = {
        description = "Transparent WireGuard proxy tunnel to netproxy MicroVM";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        wantedBy = lib.optional autoStart "multi-user.target";
        unitConfig.ConditionPathExists = [
          "/run/wg-proxy-keys/private.key"
          "/run/wg-proxy-keys/netproxy.pub"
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
          ip address add ${wgIp}/24 dev wg-proxy
          wg set wg-proxy \
            private-key /run/wg-proxy-keys/private.key \
            fwmark 51820 \
            peer "$(cat /run/wg-proxy-keys/netproxy.pub)" \
            endpoint "${netproxyIp}:${toString wgPort}" \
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

  # Common baseline shared by all security-compartmentalized MicroVMs.
  mkBaseGuest =
    {
      name,
      ip,
      mac,
      cid,
      vcpu,
      mem,
      hypervisor ? "cloud-hypervisor",
      enableGpu ? false,
      gpuHostmem ? "1G",
      tapId ? "vm-${name}",
      extraShares ? [ ],
      extraVolumes ? [ ],
    }:
    {
      system.stateVersion = lib.trivial.release;
      networking.hostName = name;
      time.timeZone = "Asia/Shanghai";

      microvm = {
        inherit hypervisor vcpu mem;
        # Free-page reporting returns unused RAM to the host automatically.
        balloon = true;
        deflateOnOOM = true;
        vsock.cid = cid;
        vsock.ssh.enable = true;

        interfaces = [
          {
            type = "tap";
            id = tapId;
            inherit mac;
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
      // lib.optionalAttrs enableGpu {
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
          address = [ "${ip}/24" ];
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

  cjkFonts = with pkgs; [
    noto-fonts
    noto-fonts-cjk-sans
    noto-fonts-color-emoji
    jetbrains-mono
    dejavu_fonts
  ];
in
{
  # ---------------------------------------------------------------------------
  # 1. netproxy: WireGuard gateway + sing-box TUN proxy (optional/toggleable)
  #    Replaces bare-metal root sing-box & clash-verge on host.
  #    - Accepts wg-proxy tunnels from client MicroVMs (and optionally host).
  #    - When sing-box is running (with TUN), captures all forwarded traffic transparently.
  #    - When sing-box is stopped, NAT-forwards wg-proxy traffic directly to the internet.
  # ---------------------------------------------------------------------------
  netproxy = {
    inherit pkgs;
    autostart = vmOpt "netproxy" "autostart" true;

    config = lib.mkMerge [
      (mkBaseGuest {
        name = "netproxy";
        ip = netproxyIp;
        mac = "02:00:00:17:70:11";
        cid = 11;
        vcpu = vmOpt "netproxy" "vcpu" 2;
        mem = vmOpt "netproxy" "mem" 1024;
        extraShares = [
          {
            proto = "virtiofs";
            tag = "sing-box-cfg";
            source = "/etc/sing-box";
            mountPoint = "/etc/sing-box";
            readOnly = true;
          }
        ]
        ++ lib.optional wgEnabled {
          proto = "virtiofs";
          tag = "wg-keys";
          source = "${wgKeyDir}/netproxy";
          mountPoint = "/run/wg-proxy-keys";
          readOnly = true;
        };
        extraVolumes = [
          {
            image = "netproxy-var.img";
            label = "netproxy-var";
            mountPoint = "/var/lib/sing-box";
            size = 1024;
          }
        ];
      })
      {
        boot.kernel.sysctl = {
          "net.ipv4.ip_forward" = 1;
          "net.ipv4.conf.all.rp_filter" = 2;
          "net.ipv4.conf.default.rp_filter" = 2;
        };

        networking.nftables.enable = true;

        # Expose WireGuard (51820/udp) and mixed HTTP/SOCKS5 proxy (7890); restrict SSH (22)
        # strictly to the host gateway so compromised client MicroVMs cannot reach netproxy's sshd.
        services.openssh.openFirewall = false;

        networking.firewall = {
          checkReversePath = "loose";
          filterForward = true;
          allowedTCPPorts = [
            7890
          ];
          allowedUDPPorts = [
            7890
          ]
          ++ lib.optional wgEnabled wgPort;

          # Critical for sing-box `auto_redirect: true`:
          # sing-box redirects forwarded TCP/UDP flows from `wg-proxy` in prerouting (`redirect to :<ephemeral>`),
          # which delivers packets to the local `input` hook with `ct status dnat` (NOT `forward`).
          # Without accepting `ct status dnat` here, nixos-fw drops all redirected TCP traffic from client VMs.
          extraInputRules = ''
            ip saddr ${gateway} tcp dport 22 accept comment "Allow host SSH to netproxy"
            iifname "wg-proxy" ct status dnat accept comment "Allow sing-box auto_redirect from WireGuard peers"
            iifname "singtun*" accept comment "Allow sing-box TUN stack local delivery"
          '';

          # Strict peer-to-peer and RFC1918/Tailscale isolation inside the WireGuard tunnel:
          # - Client VMs on wg-proxy CANNOT talk to each other.
          # - Client VMs on wg-proxy CANNOT reach RFC1918 LANs or Tailscale.
          # - Public internet traffic is forwarded (captured by singtun when sing-box is up,
          #   or NATed directly out eth0/en* when sing-box is stopped).
          extraForwardRules = ''
            iifname "wg-proxy" oifname "wg-proxy" drop comment "Block peer-to-peer traffic between MicroVMs"
            iifname "wg-proxy" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop comment "Block tunnel peers from private/LAN/Tailscale"
            iifname "wg-proxy" accept comment "Allow tunnel peers to public internet or singtun"
            iifname "singtun*" oifname "wg-proxy" accept comment "Allow sing-box TUN replies to tunnel peers"
          '';
        };

        # Enforce tunnel peer isolation BEFORE sing-box's prerouting auto_redirect hooks
        # (dstnat - 1 / dstnat + 2), so compromised client VMs cannot bypass forward-chain drops
        # via sing-box redirect. Leaves 198.18.0.0/15 (sing-box fakeip) untouched.
        networking.nftables.tables.wg-isolation = {
          family = "inet";
          content = ''
            chain prerouting {
              type filter hook prerouting priority mangle - 10; policy accept;
              iifname "wg-proxy" ip daddr ${netproxyWgIp} icmp type echo-request accept comment "Allow ping to wg-proxy gateway"
              iifname "wg-proxy" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop comment "Block tunnel peers from private/LAN/Tailscale/netproxy before sing-box"
              iifname "wg-proxy" ip6 daddr { fd00::/8, fe80::/10 } drop comment "Block tunnel peers from private IPv6 before sing-box"
            }
          '';
        };

        # Masquerade direct outbound traffic from wg-proxy (when sing-box TUN is stopped)
        # while preserving real peer source IPs into singtun* (enabling per-VM sing-box rules).
        networking.nftables.tables.wg-nat = {
          family = "ip";
          content = ''
            chain postrouting {
              type nat hook postrouting priority srcnat; policy accept;
              ip saddr ${wgSubnet}.0/24 oifname != { "wg-proxy", "singtun*" } masquerade
            }
          '';
        };

        systemd.services.wg-proxy = lib.mkIf wgEnabled {
          description = "WireGuard proxy gateway server inside netproxy MicroVM";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          wantedBy = [ "multi-user.target" ];
          unitConfig.ConditionPathExists = [
            "/run/wg-proxy-keys/private.key"
            "/run/wg-proxy-keys/peers.conf"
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
            ip address add ${netproxyWgIp}/24 dev wg-proxy
            wg set wg-proxy \
              listen-port ${toString wgPort} \
              private-key /run/wg-proxy-keys/private.key
            wg addconf wg-proxy /run/wg-proxy-keys/peers.conf
            ip link set mtu 1420 up dev wg-proxy
          '';
          preStop = ''
            ip link del dev wg-proxy 2>/dev/null || true
          '';
        };

        services.sing-box.enable = true;

        systemd.services.sing-box = {
          after = [
            "network-online.target"
            "wg-proxy.service"
          ];
          wants = [ "network-online.target" ];
          wantedBy = lib.mkForce (
            lib.optional (vmOpt "netproxy" "enableTunProxy" true) "multi-user.target"
          );
          unitConfig.ConditionPathExists = "/etc/sing-box/config.json";
          serviceConfig = {
            ExecStartPre = lib.mkForce [ "" ];
            ExecStart = lib.mkForce [
              ""
              "${lib.getExe pkgs.sing-box} -D \${STATE_DIRECTORY} -c /etc/sing-box/config.json run"
            ];
            Restart = "on-failure";
            RestartSec = "3s";
          };
        };

        environment.systemPackages = with pkgs; [
          sing-box
          wireguard-tools
          curl
          iproute2
          nftables
        ];
      }
    ];
  };

  # ---------------------------------------------------------------------------
  # 2. fileshare: Isolates high-CVE LAN file daemons (Samba SMB3 + vsftpd)
  #    Replaces bare-metal Samba/NFS/vsftpd on host. On-demand (autostart=false)
  #    and serves ONLY a dedicated shared directory (never /home/e).
  # ---------------------------------------------------------------------------
  fileshare = {
    inherit pkgs;
    autostart = vmOpt "fileshare" "autostart" false;

    config = lib.mkMerge [
      (mkBaseGuest {
        name = "fileshare";
        ip = vmOpt "fileshare" "ip" "${subnet}.10";
        mac = "02:00:00:17:70:10";
        cid = 10;
        vcpu = vmOpt "fileshare" "vcpu" 2;
        mem = vmOpt "fileshare" "mem" 1024;
        extraShares = [
          {
            proto = "virtiofs";
            tag = "shared-data";
            source = "/var/lib/microvms/fileshare/shared";
            mountPoint = "/srv/share";
            readOnly = false;
          }
        ];
        extraVolumes = [
          {
            image = "fileshare-var.img";
            label = "fileshare-var";
            mountPoint = "/var";
            size = 2048;
          }
        ];
      })
      (mkWgProxyClient {
        name = "fileshare";
        wgIp = vmOpt "fileshare" "wgIp" "${wgSubnet}.10";
        autoStart = vmOpt "fileshare" "useProxy" false;
      })
      {
        users.users.share = {
          isNormalUser = true;
          uid = ownerUid;
          group = "users";
          openssh.authorizedKeys.keys = sshKeys;
        };

        services.samba = {
          enable = true;
          openFirewall = true;
          settings = {
            global = {
              workgroup = "WORKGROUP";
              security = "user";
              "server min protocol" = "SMB3_00";
              "smb encrypt" = "required";
              "map to guest" = "never";
              "disable netbios" = "yes";
              "smb ports" = "445";
            };
            share = {
              comment = "Isolated MicroVM file share";
              path = "/srv/share";
              public = "no";
              writable = "yes";
              printable = "no";
              "create mask" = "0644";
              "force user" = "share";
              "force group" = "users";
            };
          };
        };

        services.vsftpd = {
          enable = true;
          localUsers = true;
          writeEnable = true;
          chrootlocalUser = true;
          allowWriteableChroot = true;
          localRoot = "/srv/share";
          userlist = [ "share" ];
          userlistEnable = true;
        };

        networking.firewall.allowedTCPPorts = [
          21
          22
          445
        ];
      }
    ];
  };

  # ---------------------------------------------------------------------------
  # 3. browser: Isolated untrusted web browsing (Wayland forwarded via waypipe)
  #    Zero access to host /home/e, ~/.ssh, ~/.gnupg, or ZFS.
  #    Only ~/Downloads/browser-vm is shared for explicit file exchange.
  #    Proxy routing controlled transparently at L3 via wg-proxy (`vm-proxy on|off browser`).
  # ---------------------------------------------------------------------------
  browser = {
    inherit pkgs;
    autostart = vmOpt "browser" "autostart" false;

    config = lib.mkMerge [
      (mkBaseGuest {
        name = "browser";
        ip = vmOpt "browser" "ip" "${subnet}.20";
        mac = "02:00:00:17:70:20";
        cid = 20;
        vcpu = vmOpt "browser" "vcpu" 6;
        mem = vmOpt "browser" "mem" 6144;
        hypervisor = "qemu";
        enableGpu = true;
        gpuHostmem = "2G";
        extraShares = [
          {
            proto = "virtiofs";
            tag = "browser-downloads";
            source = "${ownerHome}/Downloads/browser-vm";
            mountPoint = "/home/user/Downloads";
            readOnly = false;
          }
        ];
        extraVolumes = [
          {
            image = "browser-home.img";
            label = "browser-home";
            mountPoint = "/home/user";
            size = 16384;
          }
        ];
      })
      (mkWgProxyClient {
        name = "browser";
        wgIp = vmOpt "browser" "wgIp" "${wgSubnet}.20";
        autoStart = vmOpt "browser" "useProxy" true;
      })
      {
        users.users.user = {
          isNormalUser = true;
          uid = ownerUid;
          group = "users";
          extraGroups = [
            "video"
            "render"
          ];
          home = "/home/user";
          createHome = true;
          openssh.authorizedKeys.keys = sshKeys;
        };

        # Ensure the mounted ext4 home volume root is owned by `user:users` (mkfs.ext4 defaults to root:root 0755).
        systemd.tmpfiles.rules = [
          "z /home/user 0750 user users -"
          "d /home/user/.cache 0750 user users -"
          "d /home/user/.config 0750 user users -"
        ];

        # Hardware-accelerated OpenGL (Zink on Venus) + Vulkan (Venus) + DMABUF for waypipe & browsers.
        hardware.graphics.enable = true;
        programs.dconf.enable = true;

        fonts = {
          enableDefaultPackages = true;
          fontconfig.enable = true;
          packages = cjkFonts;
        };

        # Set in environment.variables so non-interactive SSH commands (including `waypipe server`)
        # inherit them immediately:
        # - VK_DRIVER_FILES pins Vulkan strictly to Virtio-GPU Venus (eliminates radv/vdrm probe errors).
        # - MESA_LOADER_DRIVER_OVERRIDE=zink runs OpenGL/EGL on Venus Vulkan so all DMABUFs are native
        #   Venus blob resources compatible with waypipe's Vulkan importer (avoids virgl/venus res_id mismatch).
        environment.variables = {
          VK_DRIVER_FILES = "/run/opengl-driver/share/vulkan/icd.d/virtio_icd.x86_64.json";
          MESA_LOADER_DRIVER_OVERRIDE = "zink";
        };

        environment.sessionVariables = {
          MOZ_ENABLE_WAYLAND = "1";
          NIXOS_OZONE_WL = "1";
          ELECTRON_OZONE_PLATFORM_HINT = "wayland";
          GDK_BACKEND = "wayland";
          QT_QPA_PLATFORM = "wayland";
        };

        environment.systemPackages = with pkgs; [
          waypipe
          wl-clipboard
          xdg-utils
          vulkan-tools
          firefox-devedition
          chromium
          zathura
        ];

        networking.firewall.allowedTCPPorts = [ 22 ];
      }
    ];
  };

  # ---------------------------------------------------------------------------
  # 4. aidev: Isolated AI coding agents, MCP servers, & untrusted repositories
  #    Protects host credentials/keys/repos from prompt injection & supply-chain RCE.
  #    Only ~/Workspace/sandbox is mounted at /workspace.
  #    Proxy routing controlled transparently at L3 via wg-proxy (`vm-proxy on|off aidev`).
  # ---------------------------------------------------------------------------
  aidev = {
    inherit pkgs;
    autostart = vmOpt "aidev" "autostart" false;

    config = lib.mkMerge [
      (mkBaseGuest {
        name = "aidev";
        ip = vmOpt "aidev" "ip" "${subnet}.30";
        mac = "02:00:00:17:70:30";
        cid = 30;
        vcpu = vmOpt "aidev" "vcpu" 6;
        mem = vmOpt "aidev" "mem" 8192;
        hypervisor = "qemu";
        enableGpu = true;
        gpuHostmem = "1G";
        extraShares = [
          {
            proto = "virtiofs";
            tag = "aidev-workspace";
            source = "${ownerHome}/Workspace/sandbox";
            mountPoint = "/workspace";
            readOnly = false;
          }
        ];
        extraVolumes = [
          {
            image = "aidev-home.img";
            label = "aidev-home";
            mountPoint = "/home/dev";
            size = 32768;
          }
          {
            image = "aidev-nix-rw.img";
            label = "aidev-nix-rw";
            mountPoint = "/nix/.rw-store";
            size = 16384;
          }
        ];
      })
      (mkWgProxyClient {
        name = "aidev";
        wgIp = vmOpt "aidev" "wgIp" "${wgSubnet}.30";
        autoStart = vmOpt "aidev" "useProxy" true;
      })
      {
        microvm = {
          writableStoreOverlay = "/nix/.rw-store";
          # Avoid DB conflict with persistent writable store overlay.
          registerClosure = false;
        };

        users.users.dev = {
          isNormalUser = true;
          uid = ownerUid;
          group = "users";
          home = "/home/dev";
          createHome = true;
          shell = pkgs.zsh;
          extraGroups = [
            "wheel"
            "video"
            "render"
          ];
          openssh.authorizedKeys.keys = sshKeys;
        };

        security.sudo = {
          enable = true;
          wheelNeedsPassword = false;
        };

        programs.zsh.enable = true;
        programs.nix-ld.enable = true;

        # Rootless podman inside the VM for container builds / MCP sandboxes.
        virtualisation.podman = {
          enable = true;
          dockerCompat = true;
        };

        # Ensure the mounted ext4 home volume root is owned by `dev:users` (mkfs.ext4 defaults to root:root 0755).
        systemd.tmpfiles.rules = [
          "z /home/dev 0750 dev users -"
          "d /home/dev/.cache 0750 dev users -"
          "d /home/dev/.config 0750 dev users -"
        ];

        # Hardware-accelerated OpenGL (Zink on Venus) + Vulkan (Venus) + DMABUF for GUI editors via vm-aidev-gui.
        hardware.graphics.enable = true;
        programs.dconf.enable = true;

        fonts = {
          enableDefaultPackages = true;
          fontconfig.enable = true;
          packages = cjkFonts;
        };

        environment.variables = {
          VK_DRIVER_FILES = "/run/opengl-driver/share/vulkan/icd.d/virtio_icd.x86_64.json";
          MESA_LOADER_DRIVER_OVERRIDE = "zink";
        };

        environment.sessionVariables = {
          EDITOR = "nvim";
          NIXOS_OZONE_WL = "1";
          ELECTRON_OZONE_PLATFORM_HINT = "wayland";
        };

        nix.settings.experimental-features = [
          "nix-command"
          "flakes"
        ];

        environment.systemPackages = with pkgs; [
          git
          gh
          neovim
          tmux
          ripgrep
          fd
          jq
          fzf
          curl
          wget
          gnumake
          gcc
          pkg-config
          python3
          uv
          nodejs
          waypipe
          wl-clipboard
          xdg-utils
          vulkan-tools
          podman-compose
        ];

        networking.firewall.allowedTCPPorts = [ 22 ];
      }
    ];
  };

  # Legacy experimental graphics example (updated to current microvm.nix options).
  graphics = {
    inherit pkgs;
    autostart = false;

    config = {
      system.stateVersion = lib.trivial.release;

      microvm = {
        hypervisor = "cloud-hypervisor";
        graphics.enable = true;
        balloon = true;
        mem = 2048;
        vcpu = 4;
      };

      networking.hostName = "graphical-microvm";

      services.getty.autologinUser = "user";
      users.users.user = {
        password = "";
        group = "user";
        isNormalUser = true;
        extraGroups = [
          "wheel"
          "video"
        ];
      };
      users.groups.user = { };
      security.sudo = {
        enable = true;
        wheelNeedsPassword = false;
      };

      environment.sessionVariables = {
        WAYLAND_DISPLAY = "wayland-1";
        DISPLAY = ":0";
        QT_QPA_PLATFORM = "wayland";
        GDK_BACKEND = "wayland";
        XDG_SESSION_TYPE = "wayland";
        SDL_VIDEODRIVER = "wayland";
        CLUTTER_BACKEND = "wayland";
      };

      systemd.user.services.wayland-proxy = {
        enable = true;
        description = "Wayland Proxy";
        serviceConfig = with pkgs; {
          ExecStart = "${wayland-proxy-virtwl}/bin/wayland-proxy-virtwl --virtio-gpu --x-display=0 --xwayland-binary=${xwayland}/bin/Xwayland";
          Restart = "on-failure";
          RestartSec = 5;
        };
        wantedBy = [ "default.target" ];
      };

      environment.systemPackages = with pkgs; [
        xdg-utils
        firefox-devedition
      ];

      hardware.graphics.enable = true;
    };
  };
}
