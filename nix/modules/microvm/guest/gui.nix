{
  config,
  lib,
  ...
}:

let
  hostCfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmLib = hostCfg.lib;
  guestPkgs = vmLib.guestPkgs;

  # Priority 1100 sits cleanly between base VM defaults (1500 / mkOptionDefault)
  # and specialized roles or app definitions (1000 / lib.mkDefault) as well as
  # direct host overrides (100).
  mkRoleDefault = lib.mkOverride 1100;

  enabledGuiVms = builtins.filter (vm: vm.enable && vm.gui.enable) (
    builtins.attrValues hostCfg.vms
  );

  mkGuiGuest =
    vmCfg:
    let
      g = vmCfg.gui;
    in
    {
      microvm = {
        graphics.hostmem = lib.mkDefault g.gpuHostmem;

        shares = lib.optionals (g.downloadsDir != null) [
          {
            proto = "virtiofs";
            tag = "gui-downloads";
            source = g.downloadsDir;
            mountPoint = "/home/${vmCfg.user}/Downloads";
            readOnly = false;
          }
        ];

        volumes =
          [
            {
              image = "${vmCfg.name}-home.img";
              label = vmLib.mkVolumeLabel "${vmCfg.name}-home";
              mountPoint = "/home/${vmCfg.user}";
              size = g.homeVolumeSize;
            }
          ]
          ++ lib.optionals (g.writableStoreSize != null) [
            {
              image = "${vmCfg.name}-nix-rw.img";
              label = vmLib.mkVolumeLabel "${vmCfg.name}-nix-rw";
              mountPoint = "/nix/.rw-store";
              size = g.writableStoreSize;
            }
          ];
      }
      // lib.optionalAttrs (g.writableStoreSize != null) {
        writableStoreOverlay = "/nix/.rw-store";
        # Avoid DB conflict with persistent writable store overlay.
        registerClosure = false;
      };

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

      # Hardware-accelerated OpenGL (Zink on Venus) + Vulkan (Venus) + DMABUF for waypipe & GUI apps.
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
        ])
        ++ (g.extraPackages guestPkgs);

      networking.firewall.allowedTCPPorts = [ 22 ];
    };
in
{
  # Extend `vms.<name>` with typed, composable `gui.*` role options.
  # This module defines only the reusable role (no default VM instances); concrete
  # app VMs are instantiated in `gui-apps.nix` or composed by specialized roles.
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

            homeVolumeSize = lib.mkOption {
              type = lib.types.ints.positive;
              default = 16384;
              description = "Persistent ext4 home volume size (in MiB) mounted at `/home/<user>`.";
            };

            writableStoreSize = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
              description = "Optional persistent ext4 writable Nix store overlay size (in MiB) mounted at `/nix/.rw-store`.";
            };

            gpuHostmem = lib.mkOption {
              type = lib.types.str;
              default = "1G";
              description = "QEMU virtio-gpu-gl hostmem size for Venus Vulkan DMABUF allocations.";
            };

            defaultCommand = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Default GUI command launched by `vm-<name>-gui` when invoked without arguments.";
            };

            extraPackages = lib.mkOption {
              type = lib.types.functionTo (lib.types.listOf lib.types.package);
              default = _: [ ];
              example = lib.literalExpression "pkgs: [ pkgs.zotero ]";
              description = "Function `guestPkgs -> [ packages ]` adding packages inside this GUI VM.";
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
            guestModules = [ (mkGuiGuest config) ];
          };
        }
      )
    );
  };

  config = {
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
