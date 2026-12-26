{
  config,
  lib,
  ...
}:

let
  hostCfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmLib = hostCfg.lib;

  # Priority 1100 sits cleanly between option defaults (1500 / mkOptionDefault)
  # and app definitions (1000 / lib.mkDefault) or direct host overrides (100).
  mkRoleDefault = lib.mkOverride 1100;

  enabledGuiVms = builtins.filter (vm: vm.enable && vm.gui.enable) (builtins.attrValues hostCfg.vms);

  # Reusable GUI NixOS guest module composing `baseGuestModule`:
  # sets base guest defaults (`guest.homeVolumeSize`) and layers Wayland/Waypipe,
  # Virtio-GPU Venus/Zink, CJK fonts, video/render groups, and optional Downloads share.
  guiGuestModule =
    vmCfg:
    let
      g = vmCfg.gui;
    in
    { lib, pkgs, ... }:
    {
      key = "microvm-guest-gui:${vmCfg.name}";
      imports = [ (vmLib.baseGuestModule vmCfg) ];

      guest.homeVolumeSize = mkRoleDefault 16384;

      microvm.shares = lib.optionals (g.downloadsDir != null) [
        {
          proto = "virtiofs";
          tag = "gui-downloads";
          source = g.downloadsDir;
          mountPoint = "/home/${vmCfg.user}/Downloads";
          readOnly = false;
        }
      ];

      users.users.${vmCfg.user}.extraGroups = [
        "video"
        "render"
      ];

      # Hardware-accelerated OpenGL (Zink on Venus) + Vulkan (Venus) + DMABUF for waypipe & GUI apps.
      hardware.graphics.enable = true;
      programs.dconf.enable = true;

      fonts = {
        enableDefaultPackages = true;
        fontconfig.enable = true;
        packages = with pkgs; [
          noto-fonts
          noto-fonts-cjk-sans
          noto-fonts-color-emoji
          jetbrains-mono
          dejavu_fonts
        ];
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
      ];
    };
in
{
  # Extend `vms.<name>` with typed, composable `gui.*` role options.
  # This module defines only the reusable GUI role (no default VM instances);
  # concrete app VMs are instantiated in `gui-apps.nix` and customize guest behavior via `guestConfig`.
  options.prefs.microvmIsolation.vms = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          options.gui = {
            enable = lib.mkEnableOption "GPU-accelerated isolated GUI role (waypipe over VSOCK)";

            downloadsDir = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = "${vmLib.ownerHome}/Downloads/${name}-vm";
              description = "Host directory shared read-write at `/home/<user>/Downloads` inside this VM, or `null` to disable.";
            };

            defaultCommand = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Default GUI command launched by `vm-<name>-gui` when invoked without arguments.";
            };

            apps = lib.mkOption {
              type = lib.types.listOf vmLib.vmAppSubmodule;
              default = [ ];
              description = "Host `.desktop` entries and CLI wrappers for GUI applications inside this VM.";
            };
          };

          config = lib.mkIf config.gui.enable {
            roles = [ "gui" ];
            description = mkRoleDefault "${name} (isolated GUI application via waypipe)";
            autostart = mkRoleDefault false;
            vcpu = mkRoleDefault 4;
            mem = mkRoleDefault 4096;
            user = mkRoleDefault "user";
            gpu = mkRoleDefault true;
            hypervisor = mkRoleDefault "qemu";
            isolated = mkRoleDefault true;
            wgRole = mkRoleDefault "client";
            useProxy = mkRoleDefault true;
            guestConfig = guiGuestModule config;
          };
        }
      )
    );
  };

  config = {
    prefs.microvmIsolation.lib.guiGuestModule = guiGuestModule;

    systemd.tmpfiles.rules = lib.mkIf hostCfg.enable (
      map (vm: "d ${vm.gui.downloadsDir} 0750 ${legacy.owner} ${legacy.ownerGroup} -") (
        builtins.filter (vm: vm.gui.downloadsDir != null) enabledGuiVms
      )
    );

    environment.systemPackages = lib.mkIf hostCfg.enable (
      lib.concatMap (
        vmCfg:
        let
          g = vmCfg.gui;
          primaryLauncher = vmLib.mkVmGuiLauncher {
            vmName = vmCfg.name;
            defaultCommand = g.defaultCommand;
          };
          wrappedApps = lib.concatLists (
            map (
              app:
              vmLib.mkVmApp (
                {
                  inherit (app)
                    pkg
                    desktopId
                    binName
                    lockedCommand
                    defaultCommand
                    desktopFile
                    desktopName
                    extraKeywords
                    ;
                  vmName = vmCfg.name;
                }
                // lib.optionalAttrs (app.nameSuffix != null) {
                  inherit (app) nameSuffix;
                }
              )
            ) g.apps
          );
        in
        [ primaryLauncher ] ++ wrappedApps
      ) enabledGuiVms
    );
  };
}
