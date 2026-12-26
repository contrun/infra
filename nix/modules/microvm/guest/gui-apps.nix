{
  lib,
  pkgs,
  ...
}:

let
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
        gpuHostmem = lib.mkDefault gpuHostmem;
        homeVolumeSize = lib.mkDefault homeVolumeSize;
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
  config.prefs.microvmIsolation.vms = {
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
  };
}
