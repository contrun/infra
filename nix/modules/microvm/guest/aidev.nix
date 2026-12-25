{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmCfg = cfg.vms.aidev;
  vmLib = cfg.lib;
  guestPkgs = vmLib.guestPkgs;

  vmAidev = pkgs.writeShellApplication {
    name = "vm-aidev";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      netcat
      coreutils
    ];
    text = ''
      ${vmLib.mkEnsureVmSnippet "aidev" vmCfg.ip}
      if [ "$#" -eq 0 ]; then
        exec ssh -t ${vmCfg.name}.vm "cd /workspace && exec \$SHELL -l"
      else
        exec ssh -t ${vmCfg.name}.vm -- "$@"
      fi
    '';
  };

  vmAidevGui = vmLib.mkVmGuiLauncher {
    name = "vm-aidev-gui";
    vmName = "aidev";
  };
in
{
  config = lib.mkMerge [
    {
      prefs.microvmIsolation.vms.aidev = {
        description = lib.mkDefault "aidev (AI coding agents & untrusted repo isolation)";
        autostart = lib.mkDefault false;
        vcpu = lib.mkDefault 6;
        mem = lib.mkDefault 8192;
        hostOctet = lib.mkDefault 30;
        user = lib.mkDefault "dev";
        gpu = lib.mkDefault true;
        useProxy = lib.mkDefault true;
        dependsOn = lib.mkDefault (
          lib.optional (cfg.wgProxy.enable && (vmCfg.useProxy || vmCfg.proxyOnly)) "netproxy"
        );
      };
    }

    (lib.mkIf (cfg.enable && vmCfg.enable) {
      # -----------------------------------------------------------------------
      # aidev: Isolated AI coding agents, MCP servers, & untrusted repositories
      #   Protects host credentials/keys/repos from prompt injection & supply-chain RCE.
      #   Only ~/Workspace/sandbox is mounted at /workspace.
      #   Proxy routing controlled transparently at L3 via wg-proxy (`vm-proxy on|off aidev`).
      # -----------------------------------------------------------------------
      microvm.vms.aidev = {
        pkgs = guestPkgs;
        inherit (vmCfg) autostart;

        config = lib.mkMerge [
          (vmLib.mkBaseGuest {
            inherit vmCfg;
            hypervisor = "qemu";
            gpuHostmem = "1G";
            extraShares = [
              {
                proto = "virtiofs";
                tag = "aidev-workspace";
                source = "${vmLib.ownerHome}/Workspace/sandbox";
                mountPoint = "/workspace";
                readOnly = false;
              }
            ];
            extraVolumes = [
              {
                image = "aidev-home.img";
                label = "aidev-home";
                mountPoint = "/home/${vmCfg.user}";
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
          (vmLib.mkWgProxyClient vmCfg)
          {
            microvm = {
              writableStoreOverlay = "/nix/.rw-store";
              # Avoid DB conflict with persistent writable store overlay.
              registerClosure = false;
            };

            users.users.${vmCfg.user} = {
              isNormalUser = true;
              uid = vmLib.ownerUid;
              group = "users";
              home = "/home/${vmCfg.user}";
              createHome = true;
              shell = guestPkgs.zsh;
              extraGroups = [
                "wheel"
                "video"
                "render"
              ];
              openssh.authorizedKeys.keys = vmLib.sshKeys;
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

            # Ensure the mounted ext4 home volume root is owned by `${vmCfg.user}:users` (mkfs.ext4 defaults to root:root 0755).
            systemd.tmpfiles.rules = [
              "z /home/${vmCfg.user} 0750 ${vmCfg.user} users -"
              "d /home/${vmCfg.user}/.cache 0750 ${vmCfg.user} users -"
              "d /home/${vmCfg.user}/.config 0750 ${vmCfg.user} users -"
            ];

            # Hardware-accelerated OpenGL (Zink on Venus) + Vulkan (Venus) + DMABUF for GUI editors via vm-aidev-gui.
            hardware.graphics.enable = true;
            programs.dconf.enable = true;

            fonts = {
              enableDefaultPackages = true;
              fontconfig.enable = true;
              packages = vmLib.cjkFonts;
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

            environment.systemPackages = with guestPkgs; [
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

      systemd.tmpfiles.rules = [
        "d ${legacy.home}/Workspace/sandbox 0750 ${legacy.owner} ${legacy.ownerGroup} -"
      ];

      environment.systemPackages = [
        vmAidev
        vmAidevGui
      ];
    })
  ];
}
