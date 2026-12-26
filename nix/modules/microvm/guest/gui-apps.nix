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

  zedWorkspaceDir = "${vmLib.ownerHome}/Workspace/sandbox";
  zedEnabled = hostCfg.enable && (hostCfg.vms ? zed) && hostCfg.vms.zed.enable;
  zedUser = if hostCfg.vms ? zed then hostCfg.vms.zed.user else "user";

  # Helper to declare a singleton GPU-accelerated MicroVM for a single GUI application.
  # Every attribute uses `lib.mkDefault` so hosts can override resources, disable a VM
  # (`prefs.microvmIsolation.vms.<name>.enable = false`), or switch `proxyGateway` cleanly.
  mkGuiAppVm =
    {
      vmName,
      pkg,
      command ? (pkg pkgs).meta.mainProgram,
      desktopId ? "vm-${vmName}",
      description ? "${vmName} (isolated GUI app via waypipe)",
      vcpu ? 4,
      mem ? 4096,
      gpuHostmem ? "1G",
      homeVolumeSize ? 16384,
      writableStoreSize ? null,
      downloadsDir ? "${vmLib.ownerHome}/Downloads/${vmName}-vm",
      extraPackages ? _: [ ],
      guestModules ? [ ],
      desktopFile ? null,
      desktopName ? null,
      extraKeywords ? [ ],
    }:
    {
      description = lib.mkDefault description;
      vcpu = lib.mkDefault vcpu;
      mem = lib.mkDefault mem;
      gui = {
        enable = lib.mkDefault true;
        downloadsDir = lib.mkDefault downloadsDir;
        gpuHostmem = lib.mkDefault gpuHostmem;
        homeVolumeSize = lib.mkDefault homeVolumeSize;
        writableStoreSize = lib.mkDefault writableStoreSize;
        defaultCommand = lib.mkDefault command;
        extraPackages = guestPkgs: [ (pkg guestPkgs) ] ++ (extraPackages guestPkgs);
        apps = lib.mkDefault [
          {
            pkg = pkg pkgs;
            inherit
              desktopId
              desktopFile
              desktopName
              extraKeywords
              ;
            lockedCommand = command;
            binName = desktopId;
          }
        ];
      };
      inherit guestModules;
    };
in
{
  # Singleton GUI application MicroVMs built on the composable `gui` role (`gui.nix`).
  config = {
    prefs.microvmIsolation.vms = {
      firefox = mkGuiAppVm {
        vmName = "firefox";
        pkg = p: p.firefox-devedition;
        command = "firefox-devedition";
        description = "firefox (untrusted web browsing via waypipe)";
        vcpu = 6;
        mem = 6144;
        gpuHostmem = "2G";
        extraPackages = p: [ p.zathura ];
      };

      chromium = mkGuiAppVm {
        vmName = "chromium";
        pkg = p: p.chromium;
        command = "chromium";
        description = "chromium (isolated web browsing via waypipe)";
        vcpu = 6;
        mem = 6144;
        gpuHostmem = "2G";
        extraPackages = p: [ p.zathura ];
      };

      thunderbird = mkGuiAppVm {
        vmName = "thunderbird";
        pkg = p: p.thunderbird;
        command = "thunderbird";
        description = "thunderbird (isolated email & calendar via waypipe)";
        extraPackages =
          p: with p; [
            zathura
            neovim
            mailutils
            fdm
            gnupg
            pinentry-curses
            pinentry-qt
            neomutt
            mu
            urlscan
            calcurse
          ];
        guestModules = [
          {
            programs.gnupg.agent.enable = true;
            environment.sessionVariables.EDITOR = "nvim";
          }
        ];
      };

      ferdium = mkGuiAppVm {
        vmName = "ferdium";
        pkg = p: p.ferdium;
        command = "ferdium";
        description = "ferdium (isolated chat & messaging via waypipe)";
        extraPackages =
          p: with p; [
            zathura
            irssi
            bitlbee
            mcabber
          ];
      };

      zed = mkGuiAppVm {
        vmName = "zed";
        pkg = p: p.zed-editor;
        command = "zeditor";
        description = "zed (isolated AI coding & untrusted repo editor via waypipe)";
        vcpu = 6;
        mem = 8192;
        gpuHostmem = "1G";
        homeVolumeSize = 32768;
        writableStoreSize = 16384;
        downloadsDir = null;
        extraPackages =
          p: with p; [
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
            podman-compose
          ];
        guestModules = [
          {
            microvm.shares = [
              {
                proto = "virtiofs";
                tag = "zed-workspace";
                source = zedWorkspaceDir;
                mountPoint = "/workspace";
                readOnly = false;
              }
            ];

            users.users.${zedUser} = {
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

            environment.sessionVariables.EDITOR = "nvim";

            nix.settings.experimental-features = [
              "nix-command"
              "flakes"
            ];
          }
        ];
      };
    };

    systemd.tmpfiles.rules = lib.optional zedEnabled "d ${zedWorkspaceDir} 0750 ${legacy.owner} ${legacy.ownerGroup} -";
  };
}
