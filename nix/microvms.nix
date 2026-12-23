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

  vmOpt =
    name: field: default:
    (vmsCfg.${name} or { }).${field} or default;

  netproxyIp = vmOpt "netproxy" "ip" "${subnet}.11";
  dnsServers = [
    "1.1.1.1"
    "9.9.9.9"
    "223.5.5.5"
  ];

  ownerUid = prefs.ownerUid or 1000;
  ownerHome = prefs.home or "/home/e";
  sshKeys = (prefs.privilegedKeys or [ ]) ++ (prefs.authorizedKeys or [ ]);

  # Common baseline shared by all security-compartmentalized MicroVMs.
  mkBaseGuest =
    {
      name,
      ip,
      mac,
      cid,
      vcpu,
      mem,
      tapId ? "vm-${name}",
      extraShares ? [ ],
      extraVolumes ? [ ],
    }:
    {
      system.stateVersion = lib.trivial.release;
      networking.hostName = name;
      time.timeZone = "Asia/Shanghai";

      microvm = {
        hypervisor = "cloud-hypervisor";
        inherit vcpu mem;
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
        ]
        ++ extraShares;

        volumes = extraVolumes;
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
      services.openssh = {
        enable = true;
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
  # 1. netproxy: Isolates root network proxy / TLS / packet parsing (sing-box)
  #    Replaces bare-metal root sing-box & clash-verge on host.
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
        ];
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
        services.sing-box.enable = true;

        systemd.services.sing-box = {
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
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

        # Only expose mixed proxy port (7890) and SSH (22) inside the MicroVM subnet.
        networking.firewall = {
          allowedTCPPorts = [
            22
            7890
          ];
          allowedUDPPorts = [ 7890 ];
        };

        environment.systemPackages = with pkgs; [
          sing-box
          curl
          iproute2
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
        vcpu = vmOpt "browser" "vcpu" 4;
        mem = vmOpt "browser" "mem" 4096;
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
      {
        users.users.user = {
          isNormalUser = true;
          uid = ownerUid;
          group = "users";
          home = "/home/user";
          createHome = true;
          openssh.authorizedKeys.keys = sshKeys;
        };

        fonts = {
          enableDefaultPackages = true;
          fontconfig.enable = true;
          packages = cjkFonts;
        };

        environment.sessionVariables = {
          MOZ_ENABLE_WAYLAND = "1";
          NIXOS_OZONE_WL = "1";
          ELECTRON_OZONE_PLATFORM_HINT = "wayland";
          GDK_BACKEND = "wayland";
          QT_QPA_PLATFORM = "wayland";
          HTTP_PROXY = "http://${netproxyIp}:7890";
          HTTPS_PROXY = "http://${netproxyIp}:7890";
          ALL_PROXY = "socks5h://${netproxyIp}:7890";
          NO_PROXY = "localhost,127.0.0.1,${subnet}.0/24";
        };

        environment.systemPackages = with pkgs; [
          waypipe
          wl-clipboard
          xdg-utils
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
          extraGroups = [ "wheel" ];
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

        fonts = {
          enableDefaultPackages = true;
          fontconfig.enable = true;
          packages = cjkFonts;
        };

        environment.sessionVariables = {
          EDITOR = "nvim";
          NIXOS_OZONE_WL = "1";
          ELECTRON_OZONE_PLATFORM_HINT = "wayland";
          HTTP_PROXY = "http://${netproxyIp}:7890";
          HTTPS_PROXY = "http://${netproxyIp}:7890";
          ALL_PROXY = "socks5h://${netproxyIp}:7890";
          NO_PROXY = "localhost,127.0.0.1,${subnet}.0/24";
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
