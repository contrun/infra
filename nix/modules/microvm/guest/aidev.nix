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

  enabledAidevVms = builtins.filter (vm: vm.enable && vm.aidev.enable) (
    builtins.attrValues hostCfg.vms
  );

  mkAidevGuest =
    vmCfg:
    let
      ai = vmCfg.aidev;
    in
    {
      microvm = {
        graphics.hostmem = lib.mkDefault ai.gpuHostmem;
        writableStoreOverlay = "/nix/.rw-store";
        # Avoid DB conflict with persistent writable store overlay.
        registerClosure = false;

        shares = [
          {
            proto = "virtiofs";
            tag = "aidev-workspace";
            source = ai.workspaceDir;
            mountPoint = "/workspace";
            readOnly = false;
          }
        ];

        volumes = [
          {
            image = "${vmCfg.name}-home.img";
            label = vmLib.mkVolumeLabel "${vmCfg.name}-home";
            mountPoint = "/home/${vmCfg.user}";
            size = ai.homeVolumeSize;
          }
          {
            image = "${vmCfg.name}-nix-rw.img";
            label = vmLib.mkVolumeLabel "${vmCfg.name}-nix-rw";
            mountPoint = "/nix/.rw-store";
            size = ai.nixRwVolumeSize;
          }
        ];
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

      # Hardware-accelerated OpenGL (Zink on Venus) + Vulkan (Venus) + DMABUF for GUI editors.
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

      environment.systemPackages =
        (with guestPkgs; [
          git
          gh
          neovim
          zed-editor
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
        ])
        ++ (ai.extraPackages guestPkgs);

      networking.firewall.allowedTCPPorts = [ 22 ];
    };
in
{
  # Extend `vms.<name>` with typed, discoverable `aidev.*` role options.
  # Instantiate per-project sandboxes cleanly, e.g.:
  #   prefs.microvmIsolation.vms.aidev-oss.aidev = {
  #     enable = true;
  #     workspaceDir = "/home/e/Workspace/oss-sandbox";
  #   };
  options.prefs.microvmIsolation.vms = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        let
          isDefault = name == "aidev";
        in
        {
          options.aidev = {
            enable = lib.mkEnableOption "isolated AI coding agents & untrusted repository role";

            workspaceDir = lib.mkOption {
              type = lib.types.str;
              default =
                if isDefault then
                  "${vmLib.ownerHome}/Workspace/sandbox"
                else
                  "${vmLib.ownerHome}/Workspace/${name}";
              description = "Host directory shared read-write at `/workspace` inside this VM.";
            };

            homeVolumeSize = lib.mkOption {
              type = lib.types.ints.positive;
              default = 32768;
              description = "Persistent ext4 home volume size (in MiB) mounted at `/home/<user>`.";
            };

            nixRwVolumeSize = lib.mkOption {
              type = lib.types.ints.positive;
              default = 16384;
              description = "Persistent ext4 writable Nix store overlay size (in MiB) mounted at `/nix/.rw-store`.";
            };

            gpuHostmem = lib.mkOption {
              type = lib.types.str;
              default = "1G";
              description = "QEMU virtio-gpu-gl hostmem size for Venus Vulkan DMABUF allocations.";
            };

            extraPackages = lib.mkOption {
              type = lib.types.functionTo (lib.types.listOf lib.types.package);
              default = _: [ ];
              example = lib.literalExpression "pkgs: [ pkgs.rustc pkgs.cargo ]";
              description = "Function `guestPkgs -> [ packages ]` adding extra development packages inside this VM.";
            };

            apps = lib.mkOption {
              type = lib.types.listOf vmLib.vmAppSubmodule;
              default = [
                rec {
                  pkg = pkgs.zed-editor;
                  desktopId = if isDefault then "vm-zed" else "vm-zed-${name}";
                  lockedCommand = "zeditor";
                  binName = desktopId;
                }
              ];
              description = "Host `.desktop` entries and CLI wrappers for GUI applications inside this VM.";
            };
          };

          config = lib.mkIf config.aidev.enable {
            roles = [ "aidev" ];
            description = lib.mkDefault "aidev (AI coding agents & untrusted repo isolation)";
            autostart = lib.mkDefault false;
            vcpu = lib.mkDefault 6;
            mem = lib.mkDefault 8192;
            user = lib.mkDefault "dev";
            gpu = lib.mkDefault true;
            hypervisor = lib.mkDefault "qemu";
            isolated = lib.mkDefault true;
            wgRole = lib.mkDefault "client";
            useProxy = lib.mkDefault true;
            guestModules = [ (mkAidevGuest config) ];
          };
        }
      )
    );
  };

  config = {
    # Default single `aidev` instance.
    prefs.microvmIsolation.vms.aidev.aidev.enable = lib.mkDefault true;

    systemd.tmpfiles.rules = lib.mkIf hostCfg.enable (
      map (
        vm: "d ${vm.aidev.workspaceDir} 0750 ${legacy.owner} ${legacy.ownerGroup} -"
      ) enabledAidevVms
    );

    environment.systemPackages = lib.mkIf hostCfg.enable (
      lib.concatMap (
        vmCfg:
        let
          guiLauncher = vmLib.mkVmGuiLauncher {
            vmName = vmCfg.name;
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
            ) vmCfg.aidev.apps
          );
        in
        [ guiLauncher ] ++ wrappedApps
      ) enabledAidevVms
    );
  };
}
