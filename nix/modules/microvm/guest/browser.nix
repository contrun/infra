{
  config,
  lib,
  pkgs,
  ...
}:

let
  hostCfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmLib = hostCfg.lib;
  guestPkgs = vmLib.guestPkgs;

  enabledBrowserVms = builtins.filter (vm: vm.enable && vm.browser.enable) (
    builtins.attrValues hostCfg.vms
  );

  mkBrowserGuest =
    vmCfg:
    let
      br = vmCfg.browser;
    in
    {
      microvm = {
        graphics.hostmem = lib.mkDefault br.gpuHostmem;

        shares = [
          {
            proto = "virtiofs";
            tag = "browser-downloads";
            source = br.downloadsDir;
            mountPoint = "/home/${vmCfg.user}/Downloads";
            readOnly = false;
          }
        ];

        volumes = [
          {
            image = "${vmCfg.name}-home.img";
            label = vmLib.mkVolumeLabel "${vmCfg.name}-home";
            mountPoint = "/home/${vmCfg.user}";
            size = br.homeVolumeSize;
          }
        ];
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
        ++ (br.extraPackages guestPkgs);

      networking.firewall.allowedTCPPorts = [ 22 ];
    };
in
{
  # Extend `vms.<name>` with typed, discoverable `browser.*` role options.
  # Instantiate multiple isolated browser compartments cleanly, e.g.:
  #   prefs.microvmIsolation.vms.browser-work = {
  #     browser.enable = true;
  #     proxyGateway = "netproxy-us";
  #   };
  options.prefs.microvmIsolation.vms = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        let
          isDefault = name == "browser";
        in
        {
          options.browser = {
            enable = lib.mkEnableOption "GPU-accelerated isolated web browser role (waypipe over VSOCK)";

            downloadsDir = lib.mkOption {
              type = lib.types.str;
              default =
                if isDefault then
                  "${vmLib.ownerHome}/Downloads/browser-vm"
                else
                  "${vmLib.ownerHome}/Downloads/${name}-vm";
              description = "Host directory shared read-write at `/home/<user>/Downloads` inside this VM.";
            };

            homeVolumeSize = lib.mkOption {
              type = lib.types.ints.positive;
              default = 16384;
              description = "Persistent ext4 home volume size (in MiB) mounted at `/home/<user>`.";
            };

            gpuHostmem = lib.mkOption {
              type = lib.types.str;
              default = "2G";
              description = "QEMU virtio-gpu-gl hostmem size for Venus Vulkan DMABUF allocations.";
            };

            defaultCommand = lib.mkOption {
              type = lib.types.str;
              default = "firefox-devedition";
              description = "Default GUI command launched by `vm-<name>-gui` when invoked without arguments.";
            };

            extraPackages = lib.mkOption {
              type = lib.types.functionTo (lib.types.listOf lib.types.package);
              default = _: [ ];
              example = lib.literalExpression "pkgs: [ pkgs.zotero ]";
              description = "Function `guestPkgs -> [ packages ]` adding extra packages inside this browser VM.";
            };

            apps = lib.mkOption {
              type = lib.types.listOf vmLib.vmAppSubmodule;
              default = [
                rec {
                  pkg = pkgs.firefox-devedition;
                  desktopId = if isDefault then "vm-firefox" else "vm-firefox-${name}";
                  lockedCommand = "firefox-devedition";
                  binName = desktopId;
                }
                rec {
                  pkg = pkgs.chromium;
                  desktopId = if isDefault then "vm-chromium" else "vm-chromium-${name}";
                  lockedCommand = "chromium";
                  binName = desktopId;
                }
              ];
              description = "Host `.desktop` entries and CLI wrappers for GUI applications inside this VM.";
            };
          };

          config = lib.mkIf config.browser.enable {
            roles = [ "browser" ];
            description = lib.mkDefault "browser (untrusted web browsing via waypipe)";
            autostart = lib.mkDefault false;
            vcpu = lib.mkDefault 6;
            mem = lib.mkDefault 6144;
            user = lib.mkDefault "user";
            gpu = lib.mkDefault true;
            hypervisor = lib.mkDefault "qemu";
            isolated = lib.mkDefault true;
            wgRole = lib.mkDefault "client";
            useProxy = lib.mkDefault true;
            guestModules = [ (mkBrowserGuest config) ];
          };
        }
      )
    );
  };

  config = {
    # Default single `browser` instance.
    prefs.microvmIsolation.vms.browser.browser.enable = lib.mkDefault true;

    systemd.tmpfiles.rules = lib.mkIf hostCfg.enable (
      map (
        vm: "d ${vm.browser.downloadsDir} 0750 ${legacy.owner} ${legacy.ownerGroup} -"
      ) enabledBrowserVms
    );

    environment.systemPackages = lib.mkIf hostCfg.enable (
      lib.concatMap (
        vmCfg:
        let
          br = vmCfg.browser;
          primaryLauncher = vmLib.mkVmGuiLauncher {
            vmName = vmCfg.name;
            defaultCommand = br.defaultCommand;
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
            ) br.apps
          );
        in
        [ primaryLauncher ] ++ wrappedApps
      ) enabledBrowserVms
    );
  };
}
