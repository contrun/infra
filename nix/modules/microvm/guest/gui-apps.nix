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

  zedWorkspaceDir = "${vmLib.ownerHome}/Workspace/sandbox";
  zedEnabled = hostCfg.enable && (hostCfg.vms ? zed) && hostCfg.vms.zed.enable;
  zedUser = if hostCfg.vms ? zed then hostCfg.vms.zed.user else "user";

  # Helper to declare a singleton GPU-accelerated MicroVM for a single GUI application.
  # Host-level knobs use `lib.mkDefault` and guest-level overrides use a standard NixOS
  # `guestConfig` module (`deferredModule`), so hosts can override both cleanly.
  mkGuiAppVm =
    {
      vmName,
      pkg,
      command ? (pkg pkgs).meta.mainProgram,
      desktopId ? "vm-${vmName}",
      description ? "${vmName} (isolated GUI app via waypipe)",
      vcpu ? 4,
      mem ? 4096,
      downloadsDir ? "${vmLib.ownerHome}/Downloads/${vmName}-vm",
      guestConfig ? { },
      desktopFile ? null,
      desktopName ? null,
      extraKeywords ? [ ],
    }:
    let
      appGuestConfig = guestConfig;
    in
    {
      description = lib.mkDefault description;
      vcpu = lib.mkDefault vcpu;
      mem = lib.mkDefault mem;
      gui = {
        enable = lib.mkDefault true;
        downloadsDir = lib.mkDefault downloadsDir;
        defaultCommand = lib.mkDefault command;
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
      guestConfig =
        { pkgs, ... }:
        {
          imports = [ appGuestConfig ];
          environment.systemPackages = [ (pkg pkgs) ];
        };
    };
in
{
  # Singleton GUI application MicroVMs built on `guiGuestModule` (`gui.nix`).
  config = {
    prefs.microvmIsolation.vms = {
      firefox = mkGuiAppVm {
        vmName = "firefox";
        pkg = p: p.firefox-devedition;
        command = "firefox-devedition";
        description = "firefox (untrusted web browsing via waypipe)";
        vcpu = 6;
        mem = 6144;
        guestConfig =
          { lib, pkgs, ... }:
          {
            guest.gpuHostmem = lib.mkDefault "2G";
            environment.systemPackages = [ pkgs.zathura ];
          };
      };

      chromium = mkGuiAppVm {
        vmName = "chromium";
        pkg = p: p.chromium;
        command = "chromium";
        description = "chromium (isolated web browsing via waypipe)";
        vcpu = 6;
        mem = 6144;
        guestConfig =
          { lib, pkgs, ... }:
          {
            guest.gpuHostmem = lib.mkDefault "2G";
            environment.systemPackages = [ pkgs.zathura ];
          };
      };

      thunderbird = mkGuiAppVm {
        vmName = "thunderbird";
        pkg = p: p.thunderbird;
        command = "thunderbird";
        description = "thunderbird (isolated email & calendar via waypipe)";
        guestConfig =
          { pkgs, ... }:
          {
            programs.gnupg.agent.enable = true;
            environment.sessionVariables.EDITOR = "nvim";
            environment.systemPackages = with pkgs; [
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
          };
      };

      ferdium = mkGuiAppVm {
        vmName = "ferdium";
        pkg = p: p.ferdium;
        command = "ferdium";
        description = "ferdium (isolated chat & messaging via waypipe)";
        guestConfig =
          { pkgs, ... }:
          {
            environment.systemPackages = with pkgs; [
              zathura
              irssi
              bitlbee
              mcabber
            ];
          };
      };

      zed = mkGuiAppVm {
        vmName = "zed";
        pkg = p: p.zed-editor;
        command = "zeditor";
        description = "zed (isolated AI coding & untrusted repo editor via waypipe)";
        vcpu = 6;
        mem = 8192;
        downloadsDir = null;
        guestConfig =
          { lib, pkgs, ... }:
          {
            guest.homeVolumeSize = lib.mkDefault 32768;
            guest.writableStoreSize = lib.mkDefault 16384;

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
              shell = pkgs.zsh;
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

            environment.systemPackages = with pkgs; [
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
          };
      };
    };

    systemd.tmpfiles.rules = lib.optional zedEnabled "d ${zedWorkspaceDir} 0750 ${legacy.owner} ${legacy.ownerGroup} -";
  };
}
