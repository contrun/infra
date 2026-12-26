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
      isDefault = vmCfg.name == "aidev";
    in
    {
      workspaceDir = s.workspaceDir or "${vmLib.ownerHome}/Workspace/sandbox";
      homeVolumeSize = s.homeVolumeSize or 32768;
      nixRwVolumeSize = s.nixRwVolumeSize or 16384;
      gpuHostmem = s.gpuHostmem or "1G";
      extraPackages = s.extraPackages or (_: [ ]);
      apps =
        s.apps or [
          {
            pkg = pkgs.zed-editor;
            desktopId = if isDefault then "vm-zed" else "vm-zed-${vmCfg.name}";
            defaultCommand = "zeditor";
          }
        ];
    };
in
{
  config = {
    # Reusable `aidev` profile: isolated AI coding agents, MCP servers, & untrusted repositories.
    # Instantiate per-project sandboxes cleanly, e.g.:
    #   prefs.microvmIsolation.vms.aidev-oss = {
    #     profile = "aidev";
    #     settings.workspaceDir = "/home/e/Workspace/oss-sandbox";
    #   };
    prefs.microvmIsolation.profiles.aidev = {
      defaults = {
        description = "aidev (AI coding agents & untrusted repo isolation)";
        autostart = false;
        vcpu = 6;
        mem = 8192;
        user = "dev";
        gpu = true;
        hypervisor = "qemu";
        isolated = true;
        wgRole = "client";
        useProxy = true;
      };

      mkGuest =
        { vmCfg }:
        let
          s = resolveSettings vmCfg;
          extraPkgs =
            if builtins.isFunction s.extraPackages then s.extraPackages guestPkgs else s.extraPackages;
        in
        {
          pkgs = guestPkgs;
          inherit (vmCfg) autostart;

          config = lib.mkMerge [
            (vmLib.mkBaseGuest {
              inherit vmCfg;
              gpuHostmem = s.gpuHostmem;
              extraShares = [
                {
                  proto = "virtiofs";
                  tag = "aidev-workspace";
                  source = s.workspaceDir;
                  mountPoint = "/workspace";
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
                {
                  image = "${vmCfg.name}-nix-rw.img";
                  label = vmLib.mkVolumeLabel "${vmCfg.name}-nix-rw";
                  mountPoint = "/nix/.rw-store";
                  size = s.nixRwVolumeSize;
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
                ++ extraPkgs;

              networking.firewall.allowedTCPPorts = [ 22 ];
            }
          ];
        };
    };

    # Default single `aidev` instance (inherits all defaults from `profiles.aidev`).
    prefs.microvmIsolation.vms.aidev.profile = lib.mkDefault "aidev";

    systemd.tmpfiles.rules = lib.mkIf cfg.enable (
      map (vm: "d ${(resolveSettings vm).workspaceDir} 0750 ${legacy.owner} ${legacy.ownerGroup} -") (
        builtins.filter (vm: vm.enable && vm.profile == "aidev") (builtins.attrValues cfg.vms)
      )
    );

    environment.systemPackages = lib.mkIf cfg.enable (
      lib.concatMap (
        vmCfg:
        let
          s = resolveSettings vmCfg;
          shellLauncher = pkgs.writeShellApplication {
            name = "vm-${vmCfg.name}";
            runtimeInputs = with pkgs; [
              systemd
              openssh
              coreutils
            ];
            text = ''
              ${vmLib.mkEnsureVmSnippet vmCfg.name}
              if [ "$#" -eq 0 ]; then
                exec ssh -t ${vmCfg.name}.vm "cd /workspace && exec \$SHELL -l"
              else
                exec ssh -t ${vmCfg.name}.vm -- "$@"
              fi
            '';
          };
          guiLauncher = vmLib.mkVmGuiLauncher {
            name = "vm-${vmCfg.name}-gui";
            vmName = vmCfg.name;
          };
          wrappedApps = lib.concatLists (
            map (
              app:
              vmLib.mkVmApp (
                (builtins.removeAttrs app [ "usePrimaryLauncher" ])
                // {
                  vmName = vmCfg.name;
                }
              )
            ) s.apps
          );
        in
        [
          shellLauncher
          guiLauncher
        ]
        ++ wrappedApps
      ) (builtins.filter (vm: vm.enable && vm.profile == "aidev") (builtins.attrValues cfg.vms))
    );
  };
}
