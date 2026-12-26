{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmLib = cfg.lib;
  guestPkgs = vmLib.guestPkgs;

  resolveSettings =
    vmCfg:
    let
      s = vmCfg.settings;
      isDefault = vmCfg.name == "browser";
    in
    {
      downloadsDir =
        s.downloadsDir
          or (if isDefault then "${vmLib.ownerHome}/Downloads/browser-vm" else "${vmLib.ownerHome}/Downloads/${vmCfg.name}-vm");
      homeVolumeSize = s.homeVolumeSize or 16384;
      gpuHostmem = s.gpuHostmem or "2G";
      defaultCommand = s.defaultCommand or "firefox-devedition";
      extraPackages = s.extraPackages or (_: [ ]);
      apps =
        s.apps or [
          {
            pkg = pkgs.firefox-devedition;
            desktopId = "vm-${vmCfg.name}";
            usePrimaryLauncher = true;
            desktopFile = "firefox-devedition.desktop";
            desktopName =
              if isDefault then
                "VM Browser (Firefox Developer Edition)"
              else
                "[${vmCfg.name}] Firefox Developer Edition";
            extraKeywords = [
              "vm-${vmCfg.name}"
              vmCfg.name
              "browser"
              "firefox"
            ];
          }
          {
            pkg = pkgs.chromium;
            desktopId = if isDefault then "vm-chromium" else "vm-${vmCfg.name}-chromium";
            binName = if isDefault then "vm-chromium" else "vm-${vmCfg.name}-chromium";
            defaultCommand = "chromium";
            desktopFile = "chromium-browser.desktop";
            desktopName = if isDefault then "VM Chromium" else "[${vmCfg.name}] Chromium";
            extraKeywords = [
              (if isDefault then "vm-chromium" else "vm-${vmCfg.name}-chromium")
              vmCfg.name
              "browser"
              "chromium"
              "chrome"
            ];
          }
        ];
    };
in
{
  config = {
    # Reusable `browser` profile: GPU-accelerated untrusted web browsing via waypipe-over-VSOCK.
    # Instantiate multiple isolated browser compartments cleanly, e.g.:
    #   prefs.microvmIsolation.vms.browser-work = {
    #     profile = "browser";
    #     proxyGateway = "netproxy-work";
    #   };
    prefs.microvmIsolation.profiles.browser = {
      defaults = {
        description = "browser (untrusted web browsing via waypipe)";
        autostart = false;
        vcpu = 6;
        mem = 6144;
        user = "user";
        gpu = true;
        isolated = true;
        wgRole = "client";
        useProxy = true;
      };

      mkGuest =
        { vmCfg }:
        let
          s = resolveSettings vmCfg;
          extraPkgs = if builtins.isFunction s.extraPackages then s.extraPackages guestPkgs else s.extraPackages;
        in
        {
          pkgs = guestPkgs;
          inherit (vmCfg) autostart;

          config = lib.mkMerge [
            (vmLib.mkBaseGuest {
              inherit vmCfg;
              hypervisor = "qemu";
              gpuHostmem = s.gpuHostmem;
              extraShares = [
                {
                  proto = "virtiofs";
                  tag = "browser-downloads";
                  source = s.downloadsDir;
                  mountPoint = "/home/${vmCfg.user}/Downloads";
                  readOnly = false;
                }
              ];
              extraVolumes = [
                {
                  image = "${vmCfg.name}-home.img";
                  label = vmLib.mkVolumeLabel "${vmCfg.name}-home";
                  mountPoint = "/home/${vmCfg.user}";
                  size = s.homeVolumeSize;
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

              environment.systemPackages =
                (with guestPkgs; [
                  waypipe
                  wl-clipboard
                  xdg-utils
                  vulkan-tools
                  firefox-devedition
                  chromium
                  zathura
                ])
                ++ extraPkgs;

              networking.firewall.allowedTCPPorts = [ 22 ];
            }
          ];
        };
    };

    # Default single `browser` instance (inherits all defaults from `profiles.browser`).
    prefs.microvmIsolation.vms.browser.profile = lib.mkDefault "browser";

    systemd.tmpfiles.rules = lib.mkIf cfg.enable (
      map (
        vm: "d ${(resolveSettings vm).downloadsDir} 0750 ${legacy.owner} ${legacy.ownerGroup} -"
      ) (builtins.filter (vm: vm.enable && vm.profile == "browser") (builtins.attrValues cfg.vms))
    );

    environment.systemPackages = lib.mkIf cfg.enable (
      lib.concatMap (
        vmCfg:
        let
          s = resolveSettings vmCfg;
          primaryLauncher = vmLib.mkVmGuiLauncher {
            name = "vm-${vmCfg.name}";
            vmName = vmCfg.name;
            defaultCommand = s.defaultCommand;
          };
          wrappedApps = lib.concatLists (
            map (
              app:
              vmLib.mkVmApp (
                (builtins.removeAttrs app [ "usePrimaryLauncher" ])
                // {
                  vmName = vmCfg.name;
                }
                // lib.optionalAttrs (app.usePrimaryLauncher or false) {
                  launcher = primaryLauncher;
                }
              )
            ) s.apps
          );
        in
        [ primaryLauncher ] ++ wrappedApps
      ) (builtins.filter (vm: vm.enable && vm.profile == "browser") (builtins.attrValues cfg.vms))
    );
  };
}
