{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmCfg = cfg.vms.browser;
  vmLib = cfg.lib;
  guestPkgs = vmLib.guestPkgs;

  vmBrowser = vmLib.mkVmGuiLauncher {
    name = "vm-browser";
    vmName = "browser";
    defaultCommand = "firefox-devedition";
  };

  # Wrapped desktop entries (and optional CLI shims) for GUI apps running in the browser MicroVM.
  # Additional apps (e.g. zotero) can be added here with a single `vmLib.mkVmApp` call once installed in the VM.
  browserVmApps = lib.concatLists [
    (vmLib.mkVmApp {
      pkg = pkgs.firefox-devedition;
      desktopId = "vm-browser";
      vmName = "browser";
      launcher = vmBrowser;
      desktopFile = "firefox-devedition.desktop";
      desktopName = "VM Browser (Firefox Developer Edition)";
      extraKeywords = [
        "vm-browser"
        "browser"
        "firefox"
      ];
    })
    (vmLib.mkVmApp {
      pkg = pkgs.chromium;
      desktopId = "vm-chromium";
      vmName = "browser";
      binName = "vm-chromium";
      defaultCommand = "chromium";
      desktopFile = "chromium-browser.desktop";
      desktopName = "VM Chromium";
      extraKeywords = [
        "vm-chromium"
        "browser"
        "chromium"
        "chrome"
      ];
    })
  ];
in
{
  config = lib.mkMerge [
    {
      prefs.microvmIsolation.vms.browser = {
        description = lib.mkDefault "browser (untrusted web browsing via waypipe)";
        autostart = lib.mkDefault false;
        vcpu = lib.mkDefault 6;
        mem = lib.mkDefault 6144;
        hostOctet = lib.mkDefault 20;
        user = lib.mkDefault "user";
        gpu = lib.mkDefault true;
        useProxy = lib.mkDefault true;
        dependsOn = lib.mkDefault (
          lib.optional (cfg.wgProxy.enable && (vmCfg.useProxy || vmCfg.proxyOnly)) "netproxy"
        );
      };
    }

    (lib.mkIf (cfg.enable && vmCfg.enable) {
      # -----------------------------------------------------------------------
      # browser: Isolated untrusted web browsing (Wayland forwarded via waypipe)
      #   Zero access to host /home/e, ~/.ssh, ~/.gnupg, or ZFS.
      #   Only ~/Downloads/browser-vm is shared for explicit file exchange.
      #   Proxy routing controlled transparently at L3 via wg-proxy (`vm-proxy on|off browser`).
      # -----------------------------------------------------------------------
      microvm.vms.browser = {
        pkgs = guestPkgs;
        inherit (vmCfg) autostart;

        config = lib.mkMerge [
          (vmLib.mkBaseGuest {
            inherit vmCfg;
            hypervisor = "qemu";
            gpuHostmem = "2G";
            extraShares = [
              {
                proto = "virtiofs";
                tag = "browser-downloads";
                source = "${vmLib.ownerHome}/Downloads/browser-vm";
                mountPoint = "/home/${vmCfg.user}/Downloads";
                readOnly = false;
              }
            ];
            extraVolumes = [
              {
                image = "browser-home.img";
                label = "browser-home";
                mountPoint = "/home/${vmCfg.user}";
                size = 16384;
              }
            ];
          })
          (vmLib.mkWgProxyClient vmCfg)
          {
            users.users.${vmCfg.user} = {
              isNormalUser = true;
              uid = vmLib.ownerUid;
              group = "users";
              extraGroups = [
                "video"
                "render"
              ];
              home = "/home/${vmCfg.user}";
              createHome = true;
              openssh.authorizedKeys.keys = vmLib.sshKeys;
            };

            # Ensure the mounted ext4 home volume root is owned by `${vmCfg.user}:users` (mkfs.ext4 defaults to root:root 0755).
            systemd.tmpfiles.rules = [
              "z /home/${vmCfg.user} 0750 ${vmCfg.user} users -"
              "d /home/${vmCfg.user}/.cache 0750 ${vmCfg.user} users -"
              "d /home/${vmCfg.user}/.config 0750 ${vmCfg.user} users -"
            ];

            # Hardware-accelerated OpenGL (Zink on Venus) + Vulkan (Venus) + DMABUF for waypipe & browsers.
            hardware.graphics.enable = true;
            programs.dconf.enable = true;

            fonts = {
              enableDefaultPackages = true;
              fontconfig.enable = true;
              packages = vmLib.cjkFonts;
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

            environment.systemPackages = with guestPkgs; [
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

      systemd.tmpfiles.rules = [
        "d ${legacy.home}/Downloads/browser-vm 0750 ${legacy.owner} ${legacy.ownerGroup} -"
      ];

      environment.systemPackages = [ vmBrowser ] ++ browserVmApps;
    })
  ];
}
