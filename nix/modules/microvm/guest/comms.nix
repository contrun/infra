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

  enabledCommsVms = builtins.filter (vm: vm.enable && vm.comms.enable) (
    builtins.attrValues hostCfg.vms
  );

  mkCommsGuest =
    vmCfg:
    let
      cm = vmCfg.comms;
    in
    {
      microvm = {
        graphics.hostmem = lib.mkDefault cm.gpuHostmem;

        shares = [
          {
            proto = "virtiofs";
            tag = "comms-downloads";
            source = cm.downloadsDir;
            mountPoint = "/home/${vmCfg.user}/Downloads";
            readOnly = false;
          }
        ];

        volumes = [
          {
            image = "${vmCfg.name}-home.img";
            label = vmLib.mkVolumeLabel "${vmCfg.name}-home";
            mountPoint = "/home/${vmCfg.user}";
            size = cm.homeVolumeSize;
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

      # Hardware-accelerated OpenGL (Zink on Venus) + Vulkan (Venus) + DMABUF for waypipe & GUI comms apps.
      hardware.graphics.enable = true;
      programs.dconf.enable = true;
      programs.gnupg.agent.enable = true;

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
        EDITOR = "nvim";
        MOZ_ENABLE_WAYLAND = "1";
        NIXOS_OZONE_WL = "1";
        ELECTRON_OZONE_PLATFORM_HINT = "wayland";
        GDK_BACKEND = "wayland";
        QT_QPA_PLATFORM = "wayland";
      };

      environment.systemPackages =
        (with guestPkgs; [
          # Waypipe / desktop / attachment & composing utilities
          waypipe
          wl-clipboard
          xdg-utils
          vulkan-tools
          zathura
          neovim

          # Email, mail fetching & GPG packages from nix/modules/common.nix
          mailutils
          fdm
          gnupg
          pinentry-curses
          pinentry-qt

          # Email, chat, messaging & calendar packages from nix/home-manager/home.nix
          thunderbird
          ferdium
          neomutt
          mu
          urlscan
          irssi
          bitlbee
          mcabber
          calcurse
        ])
        ++ (cm.extraPackages guestPkgs);

      networking.firewall.allowedTCPPorts = [ 22 ];
    };
in
{
  # Extend `vms.<name>` with typed, discoverable `comms.*` role options.
  # Instantiate multiple isolated communications compartments cleanly, e.g.:
  #   prefs.microvmIsolation.vms.comms-work = {
  #     comms.enable = true;
  #     proxyGateway = "netproxy-us";
  #   };
  options.prefs.microvmIsolation.vms = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        let
          isDefault = name == "comms";
        in
        {
          options.comms = {
            enable = lib.mkEnableOption "isolated communications role (email, chat & messaging via waypipe over VSOCK)";

            downloadsDir = lib.mkOption {
              type = lib.types.str;
              default =
                if isDefault then
                  "${vmLib.ownerHome}/Downloads/comms-vm"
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
              default = "1G";
              description = "QEMU virtio-gpu-gl hostmem size for Venus Vulkan DMABUF allocations.";
            };

            defaultCommand = lib.mkOption {
              type = lib.types.str;
              default = "thunderbird";
              description = "Default GUI command launched by `vm-<name>-gui` when invoked without arguments.";
            };

            extraPackages = lib.mkOption {
              type = lib.types.functionTo (lib.types.listOf lib.types.package);
              default = _: [ ];
              example = lib.literalExpression "pkgs: [ pkgs.signal-desktop ]";
              description = "Function `guestPkgs -> [ packages ]` adding extra packages inside this comms VM.";
            };

            apps = lib.mkOption {
              type = lib.types.listOf vmLib.vmAppSubmodule;
              default = [
                rec {
                  pkg = pkgs.thunderbird;
                  desktopId = if isDefault then "vm-thunderbird" else "vm-thunderbird-${name}";
                  lockedCommand = "thunderbird";
                  binName = desktopId;
                }
                rec {
                  pkg = pkgs.ferdium;
                  desktopId = if isDefault then "vm-ferdium" else "vm-ferdium-${name}";
                  lockedCommand = "ferdium";
                  binName = desktopId;
                }
              ];
              description = "Host `.desktop` entries and CLI wrappers for GUI applications inside this VM.";
            };
          };

          config = lib.mkIf config.comms.enable {
            roles = [ "comms" ];
            description = lib.mkDefault "comms (isolated email, chat & messaging via waypipe)";
            autostart = lib.mkDefault false;
            vcpu = lib.mkDefault 4;
            mem = lib.mkDefault 4096;
            user = lib.mkDefault "user";
            gpu = lib.mkDefault true;
            hypervisor = lib.mkDefault "qemu";
            isolated = lib.mkDefault true;
            wgRole = lib.mkDefault "client";
            useProxy = lib.mkDefault true;
            guestModules = [ (mkCommsGuest config) ];
          };
        }
      )
    );
  };

  config = {
    # Default single `comms` instance.
    prefs.microvmIsolation.vms.comms.comms.enable = lib.mkDefault true;

    systemd.tmpfiles.rules = lib.mkIf hostCfg.enable (
      map (
        vm: "d ${vm.comms.downloadsDir} 0750 ${legacy.owner} ${legacy.ownerGroup} -"
      ) enabledCommsVms
    );

    environment.systemPackages = lib.mkIf hostCfg.enable (
      lib.concatMap (
        vmCfg:
        let
          cm = vmCfg.comms;
          primaryLauncher = vmLib.mkVmGuiLauncher {
            vmName = vmCfg.name;
            defaultCommand = cm.defaultCommand;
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
            ) cm.apps
          );
        in
        [ primaryLauncher ] ++ wrappedApps
      ) enabledCommsVms
    );
  };
}
