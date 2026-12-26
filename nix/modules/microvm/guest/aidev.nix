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
            image = "${vmCfg.name}-nix-rw.img";
            label = vmLib.mkVolumeLabel "${vmCfg.name}-nix-rw";
            mountPoint = "/nix/.rw-store";
            size = ai.nixRwVolumeSize;
          }
        ];
      };

      # Extends the base normal user created by the composed `gui` role.
      users.users.${vmCfg.user} = {
        shell = guestPkgs.zsh;
        extraGroups = [ "wheel" ];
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

      environment.sessionVariables = {
        EDITOR = "nvim";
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
          podman-compose
        ])
        ++ (ai.extraPackages guestPkgs);
    };
in
{
  # Extend `vms.<name>` with typed, discoverable `aidev.*` role options.
  # Composes the reusable `gui` role (`gui.nix`) for GPU/Wayland/home-volume/launchers
  # and layers on the dev sandbox (workspace share, writable Nix store overlay, podman, toolchain).
  # Instantiate per-project sandboxes cleanly, e.g.:
  #   prefs.microvmIsolation.vms.aidev-oss.aidev = {
  #     enable = true;
  #     workspaceDir = "/home/e/Workspace/oss-sandbox";
  #   };
  options.prefs.microvmIsolation.vms = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          options.aidev = {
            enable = lib.mkEnableOption "isolated AI coding agents & untrusted repository role";

            workspaceDir = lib.mkOption {
              type = lib.types.str;
              default =
                if name == "aidev" then
                  "${vmLib.ownerHome}/Workspace/sandbox"
                else
                  "${vmLib.ownerHome}/Workspace/${name}";
              description = "Host directory shared read-write at `/workspace` inside this VM.";
            };

            nixRwVolumeSize = lib.mkOption {
              type = lib.types.ints.positive;
              default = 16384;
              description = "Persistent ext4 writable Nix store overlay size (in MiB) mounted at `/nix/.rw-store`.";
            };

            extraPackages = lib.mkOption {
              type = lib.types.functionTo (lib.types.listOf lib.types.package);
              default = _: [ ];
              example = lib.literalExpression "pkgs: [ pkgs.rustc pkgs.cargo ]";
              description = "Function `guestPkgs -> [ packages ]` adding extra development packages inside this VM.";
            };
          };

          config = lib.mkIf config.aidev.enable {
            roles = [ "aidev" ];
            description = lib.mkDefault "aidev (AI coding agents & untrusted repo isolation)";
            vcpu = lib.mkDefault 6;
            mem = lib.mkDefault 8192;
            user = lib.mkDefault "dev";
            gui = {
              enable = true;
              downloadsDir = lib.mkDefault null;
              homeVolumeSize = lib.mkDefault 32768;
              gpuHostmem = lib.mkDefault "1G";
              apps = lib.mkDefault [
                rec {
                  pkg = pkgs.zed-editor;
                  desktopId = if name == "aidev" then "vm-zed" else "vm-zed-${name}";
                  lockedCommand = "zeditor";
                  binName = desktopId;
                }
              ];
            };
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
  };
}
