{
  config,
  pkgs,
  lib,
  options,
  inputs,
  hostname,
  system ? "x86_64-linux",
  ...
}:

let
  cfg = config.prefs.legacy;

  impure = {
    mitmproxyCAFile = "${cfg.home}/.mitmproxy/mitmproxy-ca.pem";
    sslhConfigFile = "${cfg.home}/.config/sslh/sslh.conf";
    sshAuthorizedKeys = "${cfg.home}/.ssh/authorized_keys";
  };

  # YAML is a superset of JSON.
  toYAML = name: attrs: builtins.toFile "${name}.json" (builtins.toJSON attrs);

  # Helper to make merging a ton of optional feature more clear.
  mergeOptionalConfigs =
    list: builtins.foldl' (acc: e: acc // (lib.optionalAttrs e.enable e.config)) { } list;

  mergeOptionalLists =
    list: builtins.foldl' (acc: e: acc ++ (lib.optionals e.enable e.list)) [ ] list;

  nvidiaEnabled =
    lib.elem "nvidia" config.services.xserver.videoDrivers && config.hardware.nvidia.modesetting.enable;

  defaultExtraUdevRules =
    let
      getOptionalRules = x: if (x.enable or true) then x.rules else [ ];
      fixedRules = [
        {
          rules = [
            # TPM
            ''
              KERNEL=="tpm[0-9]*", MODE="0660", OWNER="wheel"
              KERNEL=="tpmrm[0-9]*", MODE="0660", GROUP="wheel"
            ''

            ''
              KERNEL=="uinput", GROUP="${cfg.ownerGroup}", MODE="0660", OPTIONS+="static_node=uinput"
            ''

            # canokeys
            ''
              # GnuPG/pcsclite
              SUBSYSTEM!="usb", GOTO="canokeys_rules_end"
              ACTION!="add|change", GOTO="canokeys_rules_end"
              ATTRS{idVendor}=="20a0", ATTRS{idProduct}=="42d4", ENV{ID_SMARTCARD_READER}="1"
              LABEL="canokeys_rules_end"

              # FIDO2/U2F
              # note that if you find this line in 70-u2f.rules, you can ignore it
              KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="20a0", ATTRS{idProduct}=="42d4", TAG+="uaccess", GROUP="plugdev", MODE="0660"

              # make this usb device accessible for users, used in WebUSB
              # change the mode so unprivileged users can access it, insecure rule, though
              SUBSYSTEMS=="usb", ATTR{idVendor}=="20a0", ATTR{idProduct}=="42d4", MODE:="0666"
              # if the above works for WebUSB (web console), you may change into a more secure way
              # choose one of the following rules
              # note if you use "plugdev", make sure you have this group and the wanted user is in that group
              #SUBSYSTEMS=="usb", ATTR{idVendor}=="20a0", ATTR{idProduct}=="42d4", GROUP="plugdev", MODE="0660"
              #SUBSYSTEMS=="usb", ATTR{idVendor}=="20a0", ATTR{idProduct}=="42d4", TAG+="uaccess"
            ''
          ];
        }
      ];
      powerSavingRules = [
        {
          rules = [
            ''
              SUBSYSTEM=="power_supply", ATTR{status}=="Discharging", ATTR{capacity}=="[0-50]", RUN+="${pkgs.bash}/bin/bash -c 'echo balance_power > /sys/devices/system/cpu/cpufreq/policy?/energy_performance_preference'"
            ''
          ];
        }
      ];
      systemdPowerSavingRules =
        builtins.map
          (
            x: with x; {
              inherit enable;
              rules = [
                ''
                  SUBSYSTEM=="power_supply", ATTR{status}=="Discharging", ATTR{capacity}=="[0-95]", RUN+="${
                    if (x.userUnit or false) then "${pkgs.su}/bin/su ${cfg.owner} -c '" else ""
                  }${pkgs.systemd}/bin/systemctl stop ${unit}${if (x.userUnit or false) then " --user'" else ""}"
                  SUBSYSTEM=="power_supply", ATTR{status}=="Not charging", RUN+="${
                    if (x.userUnit or false) then "${pkgs.su}/bin/su ${cfg.owner} -c '" else ""
                  }${pkgs.systemd}/bin/systemctl start ${unit}${if (x.userUnit or false) then " --user'" else ""}"
                ''
              ];
            }
          )
          [
            {
              enable = cfg.enablePrometheus;
              unit = "prometheus";
            }
            {
              enable = cfg.enableSyncthing;
              unit = "syncthing";
            }
          ];
      rules =
        fixedRules
        ++ (if cfg.enablePowerSavingMode then (powerSavingRules ++ systemdPowerSavingRules) else [ ]);
      rulesList = builtins.foldl' (acc: current: acc ++ (getOptionalRules current)) [ ] rules;
    in
    builtins.concatStringsSep "\n" rulesList;
in
{
  # Legacy options migrated from nix/prefs.nix for nix/modules/common.nix.
  # Options here will be gradually extracted into standalone modules under nix/modules/.
  options.prefs.legacy = {
    # -------------------------------------------------------------------------
    # Host & Identity
    # -------------------------------------------------------------------------
    normalNodes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "ssg"
        "jxt"
        "shl"
        "mdq"
        "dbx"
        "dvm"
        "aol"
      ];
      description = "Legacy list of normal NixOS hostnames (used to assign default WireGuard host indices).";
    };

    hostname = lib.mkOption {
      type = lib.types.str;
      default = hostname;
      description = "Hostname for the NixOS system.";
    };

    hostId = lib.mkOption {
      type = lib.types.str;
      default = builtins.substring 0 8 (builtins.hashString "sha512" "hostname: ${cfg.hostname}");
      description = "8-character hexadecimal host ID (required by ZFS).";
    };

    systemStateVersion = lib.mkOption {
      type = lib.types.str;
      default = "20.09";
      description = "NixOS system.stateVersion for this host.";
    };

    nixosSystem = lib.mkOption {
      type = lib.types.str;
      default = system;
      description = "Target NixOS platform tuple (e.g. x86_64-linux, aarch64-linux).";
    };

    isLaptop = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether this host is a laptop.";
    };

    isMinimalSystem = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to build a minimal system (disables desktop/heavy services by default).";
    };

    isVagrantBox = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether this host is a Vagrant box.";
    };

    mainDomain = lib.mkOption {
      type = lib.types.str;
      default = "localhost";
      description = "Primary domain monitored by Prometheus blackbox exporter.";
    };

    # -------------------------------------------------------------------------
    # Users & SSH Keys
    # -------------------------------------------------------------------------
    owner = lib.mkOption {
      type = lib.types.str;
      default = if cfg.isVagrantBox then "vagrant" else "e";
      description = "Primary login username on this host.";
    };

    ownerUid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "UID of the primary login user.";
    };

    ownerGroup = lib.mkOption {
      type = lib.types.str;
      default = "users";
      description = "Primary group of the login user.";
    };

    ownerGroupGid = lib.mkOption {
      type = lib.types.int;
      default = 100;
      description = "GID of the primary user group.";
    };

    home = lib.mkOption {
      type = lib.types.str;
      default = "/home/${cfg.owner}";
      description = "Home directory path of the primary user.";
    };

    syncFolder = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.home}/Sync";
      description = "Primary sync directory path (used by restic backups).";
    };

    enableFallbackAccount = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to create a fallback login account.";
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCkLov3pXODoOtXhJqilCqD66wR9y38LgWm8bCwCrZPJQzsjhZ0IsyoTf5Ph6UJ73BWuyzN6KWz58cbsK1MWlAT0UA7CBtISfv+KU2k2MWMk4u+ylE0l+1eThkLE0DfvJRh4TXHrTM0aDWBzgZvtYgcydy9e1FMrIXmKp+DoTPy2WC8NS0gmOSiDwgZAjJy67Ic0uJHqvr1qPSkXqtiXywhVTC6wt/EJJOTv+g6LucpelfC3wXgtADb6p/Wxa5Et6QU3UgpeSoMke3yk6vNEIxtPiatXDMDURmmkFdxdVh6ts9Jh5aC04lZE1A/gTUTNBKdFapxgglzqDg3cg/utNlx"
      ];
      description = "SSH public keys authorized for initrd and guest access.";
    };

    privilegedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL9rXlWqIfjVL5fB2kVzN0SQO472HzUugvZGa7Q/MLk2 root@all"
      ];
      description = "Privileged SSH public keys authorized for root and owner accounts.";
    };

    # -------------------------------------------------------------------------
    # Networking, Firewall & VPN
    # -------------------------------------------------------------------------
    enableSystemdNetworkd = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable systemd-networkd.";
    };

    enableFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable the legacy NixOS firewall default in common.nix.";
    };

    enableIPv6 = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable IPv6 networking.";
    };

    proxy = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Default HTTP/HTTPS proxy URL for networking.proxy.default.";
    };

    networkController = lib.mkOption {
      type = lib.types.enum [
        "iwd"
        "wpa_supplicant"
        "none"
      ];
      default = "iwd";
      description = "Wireless network controller backend.";
    };

    enableSupplicant = lib.mkOption {
      type = lib.types.bool;
      default = cfg.networkController == "wpa_supplicant";
      description = "Whether to enable wpa_supplicant.";
    };

    enableIwd = lib.mkOption {
      type = lib.types.bool;
      default = cfg.networkController == "iwd";
      description = "Whether to enable iwd wireless daemon.";
    };

    dnsServers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "1.0.0.1"
        "8.8.4.4"
        "9.9.9.9"
        "180.76.76.76"
        "223.5.5.5"
      ];
      description = "Upstream DNS servers configured for systemd-resolved.";
    };

    enableResolved = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable systemd-resolved.";
    };

    enableTailScale = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable Tailscale.";
    };

    enableAvahi = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable Avahi mDNS daemon.";
    };

    avahiHostname = lib.mkOption {
      type = lib.types.str;
      default = cfg.hostname;
      description = "Hostname advertised by Avahi.";
    };

    wireguardIPOffsetForNixosHosts = lib.mkOption {
      type = lib.types.int;
      default = 51;
      description = "Starting IP offset for legacy WireGuard host numbering.";
    };

    wireguardHostIndex = lib.mkOption {
      type = lib.types.nullOr lib.types.int;
      default =
        let
          f =
            acc: e:
            acc
            // (
              let
                next = acc."__next__" or cfg.wireguardIPOffsetForNixosHosts;
              in
              {
                "${e}" = next;
                "__next__" = next + 1;
              }
            );
          l = builtins.foldl' f { } cfg.normalNodes;
          hostnameToIndex = builtins.removeAttrs l [ "__next__" ];
        in
        hostnameToIndex."${cfg.hostname}" or null;
      description = "Host index in the legacy wg0 WireGuard mesh.";
    };

    enableWireguard = lib.mkOption {
      type = lib.types.bool;
      default = cfg.wireguardHostIndex != null;
      description = "Whether to enable the legacy wg-quick wg0 interface.";
    };

    enableSshX11Forwarding = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable X11 forwarding in OpenSSH.";
    };

    enableSshPortForwarding = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable the restricted ssh-port-forwarding account.";
    };

    enableFail2ban = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable fail2ban when the firewall is active.";
    };

    enableWireshark = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable Wireshark capture support.";
    };

    enableContainerWired = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to auto-start the wired NixOS container.";
    };

    # -------------------------------------------------------------------------
    # Boot, Storage & Hardware
    # -------------------------------------------------------------------------
    bootloader = lib.mkOption {
      type = lib.types.enum [
        "systemd"
        "grub"
      ];
      default = "systemd";
      description = "Bootloader selection (systemd or grub).";
    };

    enableGrub = lib.mkOption {
      type = lib.types.bool;
      default = cfg.bootloader == "grub";
      description = "Whether to enable GRUB bootloader.";
    };

    enableSystemdBoot = lib.mkOption {
      type = lib.types.bool;
      default = cfg.bootloader == "systemd";
      description = "Whether to enable systemd-boot.";
    };

    enableGenerationsDir = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable boot.loader.generationsDir.";
    };

    efiCanTouchEfiVariables = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether the bootloader may modify EFI NVRAM variables.";
    };

    enableBootSSH = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable SSH inside initrd when host keys are present.";
    };

    enableCrashDump = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable kdump kernel crash dumps.";
    };

    enableBtrfs = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to install btrfs utilities (btrbk, btrfs-progs).";
    };

    enableZfs = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable OpenZFS filesystem support and services.";
    };

    enableZfsUnstable = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enableZfs;
      description = "Whether to use pkgs.zfs_unstable for ZFS.";
    };

    enableSanoid = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Sanoid ZFS snapshot management.";
    };

    sanoidDatasets = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Sanoid dataset configuration map.";
    };

    enableSyncoid = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Syncoid ZFS replication and cleanup timer.";
    };

    syncoidCommands = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Syncoid replication commands configuration map.";
    };

    enableAllFirmware = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable hardware.enableAllFirmware.";
    };

    enableRedistributableFirmware = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable hardware.enableRedistributableFirmware.";
    };

    enableGraphics = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable hardware.graphics.";
    };

    enableBumblebee = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable legacy Bumblebee hybrid graphics.";
    };

    enableBluetooth = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable Bluetooth hardware and blueman.";
    };

    enableAcpilight = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable hardware.acpilight.";
    };

    enablePowerSavingMode = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to include battery power-saving udev rules.";
    };

    enableThermald = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Intel thermald.";
    };

    enableYubico = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to install YubiKey udev rules.";
    };

    enablePcscd = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable pcscd smartcard daemon.";
    };

    enableFprintd = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable fingerprint authentication via fprintd.";
    };

    enableUdisks2 = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable udisks2.";
    };

    enablePrinting = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable CUPS printing.";
    };

    enablePipewire = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable PipeWire audio.";
    };

    extraUdevRules = lib.mkOption {
      type = lib.types.lines;
      default = defaultExtraUdevRules;
      description = "Extra udev rules configured in common.nix.";
    };

    # -------------------------------------------------------------------------
    # Security & PAM
    # -------------------------------------------------------------------------
    enablePamU2f = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable PAM U2F authentication.";
    };

    enablePamMount = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable pam_mount.";
    };

    enableGnomeKeyring = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable GNOME Keyring.";
    };

    enableGPGAgent = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable GnuPG agent.";
    };

    # -------------------------------------------------------------------------
    # Desktop, Display & Input
    # -------------------------------------------------------------------------
    consoleFont = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Explicit console font path (null chooses Terminus based on enableHidpi).";
    };

    enableHidpi = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable HiDPI settings for console and SDDM.";
    };

    dpi = lib.mkOption {
      type = lib.types.int;
      default = 144;
      description = "DPI setting for Xorg.";
    };

    enableFontConfig = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable fontconfig.";
    };

    enableInputMethods = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable input methods (fcitx5/ibus).";
    };

    enabledInputMethod = lib.mkOption {
      type = lib.types.str;
      default = "fcitx5";
      description = "Input method framework to enable (e.g. fcitx5, ibus).";
    };

    enableKeyd = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable keyd keyboard remapping service.";
    };

    enableYdotool = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable ydotool.";
    };

    enableLibInput = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable libinput touchpad/mouse support.";
    };

    enableGreetd = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable greetd login manager.";
    };

    displayManager = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = if cfg.enableGreetd then null else "gdm";
      description = "Legacy display manager selection when greetd is disabled.";
    };

    enableLightdm = lib.mkOption {
      type = lib.types.bool;
      default = cfg.displayManager == "lightdm";
      description = "Whether to enable LightDM.";
    };

    enableGdm = lib.mkOption {
      type = lib.types.bool;
      default = cfg.displayManager == "gdm";
      description = "Whether to enable GDM.";
    };

    enableSddm = lib.mkOption {
      type = lib.types.bool;
      default = cfg.displayManager == "sddm";
      description = "Whether to enable SDDM.";
    };

    enableStartx = lib.mkOption {
      type = lib.types.bool;
      default = cfg.displayManager == "startx";
      description = "Whether to enable startx display manager.";
    };

    enableXserver = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem && cfg.displayManager != null;
      description = "Whether to enable X11 server.";
    };

    enableXautolock = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enableXserver;
      description = "Whether to enable xautolock under X11.";
    };

    xWindowManager = lib.mkOption {
      type = lib.types.str;
      default = if cfg.nixosSystem == "x86_64-linux" then "xmonad" else "i3";
      description = "Default X11 window manager.";
    };

    enableXmonad = lib.mkOption {
      type = lib.types.bool;
      default = false && cfg.xWindowManager == "xmonad" && !cfg.isMinimalSystem;
      description = "Whether to enable XMonad.";
    };

    enableI3 = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable i3 window manager.";
    };

    enableSway = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable Sway Wayland compositor.";
    };

    enableSwayForGreeted = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enableSway;
      description = "Whether to configure greetd to launch Sway.";
    };

    enableXdgPortal = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enableSway;
      description = "Whether to enable xdg-desktop-portal.";
    };

    enableXdgPortalWlr = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enableSway;
      description = "Whether to enable xdg-desktop-portal-wlr.";
    };

    enableSlock = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable slock screen locker.";
    };

    enableRedshift = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Redshift color temperature service.";
    };

    videoDrivers = lib.mkOption {
      type = lib.types.nullOr (lib.types.listOf lib.types.str);
      default = null;
      description = "Optional override for services.xserver.videoDrivers.";
    };

    xSessionCommands = lib.mkOption {
      type = lib.types.lines;
      default = ''
        dunst &
        # alacritty &
        kdeconnect-indicator &
        feh --bg-fill "$(shuf -n1 -e ~/Storage/wallpapers/*)" &
        # shadowsocksControl.sh restart 4 1 &
        # systemctl --user start syncthing &
        # systemctl --user start ddns &
        # sudo iw dev wlp2s0 set power_save off &
        # ibus-daemon -drx &
        copyq &
        # # libinput-gestures-setup start &
        # autoMount.sh &
        # startupHosts.sh &
      '';
      description = "Legacy X11 displayManager.sessionCommands.";
    };

    # -------------------------------------------------------------------------
    # Shell, Dev, Nix & Virtualization
    # -------------------------------------------------------------------------
    enableSessionVariables = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to export global development environment.sessionVariables.";
    };

    extraOutputsToInstall = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra package outputs to install system-wide.";
    };

    enableDebugInfo = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable environment.enableDebugInfo.";
    };

    enableZSH = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable zsh as the primary shell.";
    };

    enableFish = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable fish shell.";
    };

    enableEmacs = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to install Emacs.";
    };

    enableJava = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable Java and JDK symlinks under /local/jdks.";
    };

    linkedJdks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default =
        if cfg.isMinimalSystem then
          [ "openjdk8" ]
        else
          [
            "openjdk21"
            "openjdk17"
            "openjdk8"
          ];
      description = "JDK packages symlinked into /local/jdks when enableJava is true.";
    };

    enableCcache = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable programs.ccache.";
    };

    enableNixLd = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable programs.nix-ld.";
    };

    enableSysdig = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable programs.sysdig.";
    };

    enableAarch64Cross = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to build with aarch64 cross-compilation overlay.";
    };

    emulatedSystems = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default =
        if cfg.nixosSystem == "x86_64-linux" then
          [
            "aarch64-linux"
            "riscv64-linux"
          ]
        else
          [ ];
      description = "Emulated binfmt target systems.";
    };

    buildMachines = lib.mkOption {
      type = lib.types.listOf lib.types.anything;
      default = [ ];
      description = "Remote Nix build machines.";
    };

    distributedBuilds = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable nix.distributedBuilds.";
    };

    buildCores = lib.mkOption {
      type = lib.types.int;
      default = 0;
      description = "Value for nix.settings.build-cores.";
    };

    maxJobs = lib.mkOption {
      type = lib.types.either lib.types.str lib.types.int;
      default = "auto";
      description = "Value for nix.settings.max-jobs.";
    };

    enableLibvirtd = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable libvirtd.";
    };

    enableVirtualboxHost = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable VirtualBox host extension pack.";
    };

    enableWaydroid = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Waydroid.";
    };

    enablePodman = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable Podman.";
    };

    replaceDockerWithPodman = lib.mkOption {
      type = lib.types.bool;
      default = cfg.isMinimalSystem;
      description = "Whether to enable Podman dockerCompat shim.";
    };

    # -------------------------------------------------------------------------
    # Services, Sync, Backups & Monitoring
    # -------------------------------------------------------------------------
    enableChrony = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable chrony NTP daemon.";
    };

    enableFcron = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable fcron.";
    };

    enablePostfix = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable Postfix local MTA.";
    };

    enableLocate = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable mlocate indexing.";
    };

    enableMpd = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable MPD music player daemon.";
    };

    enableRsyncd = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable rsync daemon.";
    };

    enableFlatpak = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Flatpak.";
    };

    enableSamba = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable bare-metal Samba server.";
    };

    enableVsftpd = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable bare-metal vsftpd FTP server.";
    };

    enableNfs = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable bare-metal NFS server.";
    };

    enableResticBackup = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable restic backups.";
    };

    enableResticPrune = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enableResticBackup;
      description = "Whether to enable restic pruning.";
    };

    enableHomeManagerSyncthing = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether Syncthing is managed via Home Manager instead of NixOS.";
    };

    enableSyncthing = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem && !cfg.enableHomeManagerSyncthing;
      description = "Whether to enable system-level Syncthing service.";
    };

    syncthingIgnores = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "roam/.emacs.d/straight"
        "roam/public"
      ];
      description = "Additional Syncthing ignore patterns.";
    };

    syncthingDevices = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default =
        let
          deviceDefault = {
            addresses = [
              "!10.144.0.0/16"
              "0.0.0.0/0"
              "::/0"
            ];
            introducer = false;
          };
        in
        builtins.mapAttrs (_: value: deviceDefault // value) {
          ssg.id = "B6UODTC-UKUQNJX-4PQBNBV-V4UVGVK-DS6FQB5-CXAQIRV-6RWH4UW-EU5W3QM";
          shl.id = "HOK7XKV-ZPCTMOV-IKROQ4D-CURZET4-XTL4PMB-HBFTJBX-K6YVCM2-YOUDNQN";
          jxt.id = "UYHCZZA-7M7LQS4-SPBWSMI-YRJJADQ-RUSBIB3-KEELCYG-QUYJIW2-R6MZGAQ";
          mdq = {
            id = "MWL5UYZ-H2YT6WE-FK3XO5X-5QX573M-3H4EJVY-T2EJPHQ-GBLAJWD-PTYRLQ3";
            introducer = true;
          };
          gcv.id = "X7QL3PP-FEKIMHT-BAVJIR5-YX77J26-42XWIJW-S5H2FCF-RIKRKB5-RU3XRAB";
          ngk.id = "OTM73BH-NPIJTKJ-3F57TCL-VNX26RO-VKW6S3M-2XTXNJC-AGPCWWQ-VO5V4AM";
          mmms.id = "K3UZTSW-DVAKHSF-E6Q3LFT-OTWDUDF-C3O7NEC-4A6XGJB-2LZYQFA-PMIRDQL";
          aol.id = "FSTAIDE-E6OUWEK-BAWARYB-T4MAXIU-RML2GS2-YLYAHJO-UBKWKBD-KQ3VLQO";
          npo.id = "NRV7EXF-JGP4GYO-2MRVGTS-CYWGISC-XBGRHYR-FCJ66UI-EGKILML-KAS2VAK";
          eik.id = "R5P4E2X-PQSJH7T-T2ZSKC4-XU2K2PK-WXWKLNZ-GZSXJ6C-IDMGHCZ-6TT7ZQ5";
          wae.id = "KXOCACZ-26VKKOO-3NRCLSH-EFRSQC2-VMKDJHE-ITD7NZN-POSZEDL-ZRUNRA6";
        };
      description = "Syncthing peer device definitions.";
    };

    syncFolders = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {
        calibre = {
          path = "${cfg.home}/Storage/Calibre";
        };
        sync = {
          path = "${cfg.home}/Sync";
        };
        upload = {
          path = "${cfg.home}/Storage/Upload";
          type = "sendonly";
        };
      };
      description = "Syncthing folder definitions.";
    };

    enablePrometheus = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Prometheus server.";
    };

    enablePrometheusAgent = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to run Prometheus in agent mode.";
    };

    enablePrometheusExporters = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.isMinimalSystem;
      description = "Whether to enable Prometheus exporters.";
    };

    enableSmartctlExporter = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enablePrometheusExporters;
      description = "Whether to enable Prometheus smartctl exporter.";
    };

    smartctlExporterDevices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Block devices monitored by smartctl exporter.";
    };

    prometheusPort = lib.mkOption {
      type = lib.types.port;
      default = 9001;
      description = "TCP listen port for Prometheus.";
    };

    edgeProxyHostnames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "nrk"
        "pkn"
      ];
      description = "Edge proxy hostnames probed by Prometheus blackbox exporter.";
    };

    enableLoki = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Grafana Loki.";
    };

    lokiHttpPort = lib.mkOption {
      type = lib.types.port;
      default = 3100;
      description = "HTTP listen port for Loki.";
    };

    lokiGrpcPort = lib.mkOption {
      type = lib.types.port;
      default = 9096;
      description = "gRPC listen port for Loki.";
    };
  };

  config = {
    security = {
      polkit = {
        extraConfig = ''
          polkit.addRule(function (action, subject) {
            if (action.id == "net.reactivated.fprint.device.enroll") {
              return polkit.Result.YES
            }
          })
        '';
      };
      pki = {
        certificateFiles =
          let
            mitmCA = lib.optionals (builtins.pathExists impure.mitmproxyCAFile) [
              (builtins.toFile "mitmproxy-ca.pem" (builtins.readFile impure.mitmproxyCAFile))
            ];
            CAs = [ ];
          in
          mitmCA ++ CAs;
      };
      pam = {
        sshAgentAuth = {
          enable = true;
        };
        u2f = {
          enable = cfg.enablePamU2f;
        };
        mount = {
          enable = cfg.enablePamMount;
          extraVolumes = [
            ''<luserconf name=".pam_mount.conf.xml" />''
            ''<fusemount>${pkgs.fuse}/bin/mount.fuse %(VOLUME) %(MNTPT) "%(before=\"-o \" OPTIONS)"</fusemount>''
            "<fuseumount>${pkgs.fuse}/bin/fusermount -u %(MNTPT)</fuseumount>"
            "<path>${pkgs.fuse}/bin:${pkgs.coreutils}/bin:${pkgs.util-linux}/bin:${pkgs.gocryptfs}/bin</path>"
          ];
        };
        services = {
          "${cfg.owner}" = {
            fprintAuth = cfg.enableFprintd;
            limits = [
              {
                domain = "*";
                type = "hard";
                item = "nofile";
                value = "131 071";
              }
              {
                domain = "*";
                type = "soft";
                item = "nofile";
                value = "131 071";
              }
            ];
            enableGnomeKeyring = cfg.enableGnomeKeyring;
            pamMount = cfg.enablePamMount;
            sshAgentAuth = true;
            setEnvironment = true;
          };

          root = {
            sshAgentAuth = true;
          };
        };
      };
      # rtkit is optional but recommended for pipewire
      rtkit.enable = true;
    };

    networking = {
      resolvconf = {
        dnsExtensionMechanism = false;
      };
      nftables = {
        enable = true;
      };
      useNetworkd = cfg.enableSystemdNetworkd;
      hostName = cfg.hostname;
      hostId = cfg.hostId;
      firewall.enable = cfg.enableFirewall;
      wg-quick =
        let
          peers = with builtins; fromJSON (readFile (./.. + "/fixtures/wireguard.json"));
          generateConfig = wireguardInstanceIndex: wireguardHostIndex: {
            inherit peers;
            address = [ "10.233.0.${builtins.toString wireguardHostIndex}/16" ];
            listenPort = 51820 + wireguardInstanceIndex;
            privateKeyFile = "/run/wireguard-private-key";
            postUp = [ "/run/secrets/wireguard-post-up" ];
          };
        in
        {
          interfaces = lib.optionalAttrs cfg.enableWireguard {
            wg0 = generateConfig 0 cfg.wireguardHostIndex;
          };
        };
      proxy.default = cfg.proxy;
      enableIPv6 = cfg.enableIPv6;
    }
    // (mergeOptionalConfigs [
      {
        enable = cfg.enableSupplicant;
        config = {
          wireless = {
            enable = true;
          };
          supplicant = {
            "WLAN" = {
              configFile = {
                writable = true;
              };
            };
          };
        };
      }
      {
        enable = cfg.enableIwd;
        config = {
          wireless = {
            iwd = {
              enable = true;
              settings = {
                Settings = {
                  AutoConnect = true;
                };
              };
            };
          };
        };
      }
    ]);

    console = {
      font =
        if cfg.consoleFont != null then
          cfg.consoleFont
        else if cfg.enableHidpi then
          "${pkgs.terminus_font}/share/consolefonts/ter-g28n.psf.gz"
        else
          "${pkgs.terminus_font}/share/consolefonts/ter-g16n.psf.gz";
    };

    i18n = {
      defaultLocale = "de_DE.UTF-8";
      supportedLocales = [
        "en_US.UTF-8/UTF-8"
        "de_DE.UTF-8/UTF-8"
        "fr_FR.UTF-8/UTF-8"
        "zh_CN.UTF-8/UTF-8"
      ];
    }
    // (mergeOptionalConfigs [
      {
        enable = cfg.enableInputMethods;
        config = {
          inputMethod = {
            enable = true;
            type = cfg.enabledInputMethod;
            ibus.engines = with pkgs.ibus-engines; [
              libpinyin
              table
              table-chinese
              table-others
            ];
            fcitx5.addons = with pkgs; [
              qt6Packages.fcitx5-chinese-addons
              fcitx5-rime
              fcitx5-table-extra
              fcitx5-table-other
            ];
          };
        };
      }
    ]);

    time = {
      timeZone = "Asia/Shanghai";
      hardwareClockInLocalTime = false;
    };

    environment = {
      etc = {
        "keyd/keyd.conf" = {
          text = ''
            [ids]
            *

            [main]
            capslock = layer(myctrl)
            leftmeta = layer(mymetaalt)
            rightalt = oneshot(altgr)
            leftcontrol = layer(meta)
            space = overload(myspace, space)

            [myctrl:C]
            [mymetaalt:M-A]

            [myspace]
            w = home
            s = end
            n = pagedown
            p = pageup
            h = left
            j = down
            k = up
            l = right
            d = delete
            i = insert
            b = backspace
            o = enter
            e = escape
            m = menu
            t = tab
            c = capslock
          '';
          mode = "0644";
        };
        hosts.mode = "0644";
      }
      // (mergeOptionalConfigs [
        {
          enable = builtins.pathExists "${cfg.home}/Workspace/infra";
          config = {
            "nix/path/config".source = "${cfg.home}/Workspace/infra";
            "nix/path/infra".source = "${cfg.home}/Workspace/infra";
          };
        }
        {
          enable = cfg.enableResolved;
          config = {
            "systemd/resolved.conf" = {
              mode = "0644";
            };
          };
        }
      ]);

      extraOutputsToInstall = cfg.extraOutputsToInstall;
      systemPackages =
        with pkgs;
        builtins.filter (x: x != null) (
          [
            man-pages
            fuse
            bindfs
            iptables
            iproute2
            ethtool
            nftables
            ipset
            dnsmasq
            wireguard-tools
            nixVersions.stable
            nix-info
            nixos-generators
            niv
            nix-serve
            (pkgs.myPackage.home-manager or home-manager)
            nixfmt
            nix-du
            nix-index
            nix-top
            fzf
            jq
            mailutils
            libnotify
            (pkgs.myPackages.lua or lua)
            # nodejs
            gdb
            gcc
            gnumake
            openssh
            trash-cli
            podman
            podman-compose
            arion
            skopeo
            usbutils
            powertop
            fail2ban
            ldns
            bind
            tree
            nix-prefetch-scripts
            # python3
            (pkgs.myPackages.pythonStable or python3)
            page
            (pkgs.myPackages.nvimdiff or null)
            ruby
            perl
            neovim
            vim
            libffi
            pciutils
            util-linux
            ntfs3g
            gnupg
            pinentry-curses
            pinentry-qt
            paperkey
            atool
            atop
            bash
            zsh
            ranger
            gptfdisk
            curl
            wget
            at
            git
            chezmoi
            coreutils
            file
            sudo
            gettext
            mimeo
            xdg-utils
            xdg-launch
            # libsecret
            mlocate
            htop
            iotop
            iftop
            nethogs
            iw
            lsof
            age
            sops
            dmidecode
            cachix
            e2fsprogs
            efibootmgr
            dbus
            cryptsetup
            exfat
            rsync
            rclone
            restic
            sshfs
            fcron
            gmp
            libcap
          ]
          ++ (mergeOptionalLists [
            {
              enable = !cfg.isMinimalSystem;
              list = [
                ly

                udiskie
                ydotool
                wev
                slurp
                # kanshi
                wayvnc
                # waypipe
                (pkgs.waylandPkgs.wlvncc or null)
                brightnessctl
                wl-clipboard
                wlroots
                wayland
                wayland-protocols
                wlr-randr
                wdisplays
                autotiling

                acpilight
                pulsemixer
                autokey

                keyd
                pixman
                libevdev

                lldb

                # Not working for now
                # error: store path '/nix/store/7phspaj5lxw5qja709r5j3ivcllp0gk2-hyhhrcbzng0kgkyv63mqhznhrp67fhf5-source-crate2nix' is not allowed to have references
                # See https://github.com/NixOS/nix/issues/5647
                # (pkgs.myPackages.helix or helix)
                helix

                # adwaita-icon-theme
                # gnome.dconf
                # gnome.gsettings-desktop-schemas
                # gnome.zenity
                # font-manager

                dunst
                fuzzel
                rofi
                picom
                blueman
                virt-manager
                fdm
                noti
                gparted

                bluez
                dmenu
                alacritty
                # gnome.seahorse
                pinentry-curses
                rxvt-unicode
                bluez-tools
                i3blocks
                i3lock
                i3status-rust
                firefox-devedition
                foot
              ];
            }
            {
              enable = cfg.enableTailScale;
              list = [ tailscale ];
            }
            {
              enable = cfg.enableZfs;
              list = [ zfsbackup ];
            }
            {
              enable = cfg.enableBtrfs;
              list = [
                btrbk
                btrfs-progs
              ];
            }
            {
              enable = cfg.enableXmonad;
              list = [ xmobar ];
            }
            {
              enable = cfg.enableEmacs;
              list = [ emacs ];
            }
            {
              enable = !cfg.isMinimalSystem && cfg.nixosSystem == "x86_64-linux";
              list = [
                # steam-run-native
                # aqemu
                bpftools
                perf
                config.boot.kernelPackages.bpftrace
                config.boot.kernelPackages.bcc
                config.boot.kernelPackages.systemtap
              ];
            }
          ])
        );
      enableDebugInfo = cfg.enableDebugInfo;
      shellAliases = {
        ssh = "ssh -C";
        bc = "bc -l";
      };
      sessionVariables = lib.optionalAttrs (cfg.enableSessionVariables) (
        let
          systemPaths = [
            "/nix/var/nix/profiles/per-user/${cfg.owner}/home-manager/home-path"
            "/run/current-system/sw"
          ];
          getPaths =
            basePaths: subdirectories:
            let
              getFullPaths = basePath: builtins.map (subfolder: "${basePath}/${subfolder}") subdirectories;
            in
            builtins.concatMap getFullPaths basePaths;
          mkPaths =
            basePaths: subdirectories: separator:
            builtins.concatStringsSep separator (getPaths basePaths subdirectories);
          headerPath = mkPaths systemPaths [ "include" ] ":";
          ldLibraryPath =
            let
              paths1 = getPaths systemPaths [ "lib" ];
              paths2 =
                with pkgs;
                lib.makeLibraryPath [
                  stdenv.cc.cc
                ];
              paths = paths1 ++ [ paths2 ];
            in
            builtins.concatStringsSep ":" paths;
          pkgconfigPath = mkPaths systemPaths [ "lib/pkgconfig" "share/pkgconfig" ] ":";
        in
        rec {
          MYSHELL = if cfg.enableZSH then "zsh" else "bash";
          GOPATH = "$HOME/.go";
          CABALPATH = "$HOME/.cabal";
          CARGOPATH = "$HOME/.cargo";
          NODE_PATH = "$HOME/.node";
          PERLBREW_ROOT = "$HOME/.perlbrew-root";
          LOCALBINPATH = "$HOME/.local/bin";

          # help building locally compiled programs
          LIBRARY_PATH = ldLibraryPath;
          # Don't set LD_LIBRARY_PATH here, there will be various problems.
          MY_LD_LIBRARY_PATH = ldLibraryPath;
          # cmake does not respect LIBRARY_PATH
          CMAKE_LIBRARY_PATH = ldLibraryPath;
          CC_LIBRARY_PATH = ldLibraryPath;

          # header files
          CPATH = headerPath;
          C_INCLUDE_PATH = headerPath;
          CPLUS_INCLUDE_PATH = headerPath;
          CMAKE_INCLUDE_PATH = headerPath;

          # pkg-config
          PKG_CONFIG_PATH = pkgconfigPath;

          PATH = [
            "$HOME/.bin"
            "$HOME/.local/bin"
          ]
          ++ (map (x: x + "/bin") [
            CABALPATH
            CARGOPATH
            GOPATH
          ])
          ++ [ "${NODE_PATH}/node_modules/.bin" ]
          ++ [ "/usr/local/bin" ];
          LESS = "-x4RFsX";
          PAGER = "less";
          EDITOR = "nvim";
        }
        // (mergeOptionalConfigs [
          {
            enable = pkgs ? myPackages;
            config = {
              # export PYTHONPATH="$MYPYTHONPATH:$PYTHONPATH"
              MYPYTHONPATH =
                (pkgs.myPackages.pythonPackages.makePythonPath or pkgs.python3Packages.makePythonPath)
                  [ (pkgs.myPackages.python or pkgs.python) ];
            };
          }
        ])
        // (mergeOptionalConfigs [
          {
            enable = nvidiaEnabled;
            config = {
              CUDA_PATH = "${pkgs.cudatoolkit}";
              CUDA_TOOLKIT_ROOT_DIR = "${pkgs.cudatoolkit}";
            };
          }
        ])
        // (mergeOptionalConfigs [
          {
            enable = cfg.enableYdotool;
            config = {
              YDOTOOL_SOCKET = "/run/ydotoold/socket";
            };
          }
        ])
      );
    };

    programs = {
      ccache = {
        enable = cfg.enableCcache;
      };
      java = {
        enable = cfg.enableJava;
      };
      ydotool = {
        enable = cfg.enableYdotool;
        group = "wheel";
      };
      gnupg.agent = {
        enable = cfg.enableGPGAgent;
        enableExtraSocket = true;
        enableBrowserSocket = true;
      };
      sysdig = {
        enable = cfg.enableSysdig;
      };
      # vim.defaultEditor = true;
      slock.enable = cfg.enableSlock;
      bash = {
        completion = {
          enable = true;
        };
      };
      fish = {
        enable = cfg.enableFish;
      };
      nix-ld = {
        enable = cfg.enableNixLd;
        libraries =
          options.programs.nix-ld.libraries.default
          ++ (with pkgs; [
            libglvnd
            glib
          ])
          ++ (with config.hardware.graphics; if enable then [ package ] else [ ])
          ++ config.hardware.graphics.extraPackages
          ++ (
            if nvidiaEnabled then
              with pkgs;
              with cudaPackages;
              [
                cudatoolkit
                cudnn
                libcublas
              ]
            else
              [ ]
          );
      };
      zsh = {
        enable = cfg.enableZSH;
        enableCompletion = true;
        ohMyZsh = {
          enable = true;
        };
        shellInit = "zsh-newuser-install() { :; }";
      };
      # light.enable = true;
      sway =
        let
          # Fix screen tearing in external display of machine with nvidia GPU
          # https://old.reddit.com/r/swaywm/comments/z98btz/external_monitor_finally_working_with_glitches/kjusdq6/
          nvidiaArgs =
            if nvidiaEnabled then
              [
                "--unsupported-gpu"
                "-Dlegacy-wl-drm"
              ]
            else
              [ ];
          nvidiaEnv =
            if nvidiaEnabled then
              ''
                export WLR_NO_HARDWARE_CURSORS=1
              ''
            else
              "";
        in
        {
          enable = cfg.enableSway;
          extraOptions = [
            "--verbose"
            "--debug"
          ]
          ++ nvidiaArgs;
          extraPackages = with pkgs; [
            swaylock
            swaybg
            swayidle
            wlrctl
            wlsunset
            i3status-rust
            alacritty
            rofi
            bemenu
            grim
            drm_info
            jq
            coreutils
            gawk
            gnused
            gnugrep
          ];
          extraSessionCommands = ''
            # For debugging purpose, if the environment variable SWAY_SKIP_SETTING_ENV is set,
            # sway will not set the environment variables.
            if [[ -z "$SWAY_SKIP_SETTING_ENV" ]]; then
              # see also https://wiki.hyprland.org/Configuring/Environment-variables/

              # Fix screen tearing in external display of machine with nvidia GPU
              # https://old.reddit.com/r/swaywm/comments/102cdqa/how_can_i_fix_my_external_screen_flickering_with/
              # Seems to be not working
              # export WLR_RENDERER=vulkan

              export TERMINAL="alacritty"
              export BROWSER="firefox-devedition"

              export _JAVA_AWT_WM_NONREPARENTING=1
              export QT_AUTO_SCREEN_SCALE_FACTOR=1
              export QT_QPA_PLATFORM="wayland;xcb"
              export QT_WAYLAND_DISABLE_WINDOWDECORATION=1
              export GDK_BACKEND=wayland,x11,*
              export XDG_CURRENT_DESKTOP=sway
              export MOZ_ENABLE_WAYLAND=1
              export CLUTTER_BACKEND=wayland
              export SDL_VIDEODRIVER=wayland

              export GTK_IM_MODULE=fcitx
              export QT_IM_MODULE=fcitx
              export XMODIFIERS=@im=fcitx

              # https://wiki.hyprland.org/Nvidia/
              export NIXOS_OZONE_WL=1

              # https://discourse.nixos.org/t/nixos-ozone-wl-1-seemingly-not-having-any-affect/56776/3
              export ELECTRON_OZONE_PLATFORM_HINT=wayland

              # https://github.com/swaywm/sway/issues/5008
              # export WLR_DRM_NO_MODIFIERS=1
              # https://wiki.archlinux.org/title/Wayland#Requirements
              # export GBM_BACKEND=nvidia-drm
              # export __GLX_VENDOR_LIBRARY_NAME=nvidia

              # https://old.reddit.com/r/swaywm/comments/17sob2b/sway_wont_launch_with_vulkan_renderer_on_nvidia/k8rkxo4/
              nvidia_priority=40
              # If $WLR_RENDERER == vulkan, then the nvidia card should be prioritized to the first
              # otherwise, nvidia card should be deprioritized to the last.
              if [[ "$WLR_RENDERER" == "vulkan" ]]; then
                nvidia_priority=40
              fi
              # https://wiki.hyprland.org/hyprland-wiki/pages/Configuring/Multi-GPU/
              wlr_drm_devices="$(drm_info -j |\
                jq -r 'with_entries(.value |= .driver.desc) | to_entries | .[] | "\(.key) \(.value)"' |\
                sed -E "s#(^\S+)\s+(.*intel.*)#\1 10#gI;
                  s#(^\S+)\s+(.*amd.*)#\1 20#gI;
                  s#(^\S+)\s+(.*nvidia.*)#\1 $nvidia_priority#gI;
                  s#(^\S+)\s+([^0-9]+$)#\1 30#gI" |\
                sort -n -k2 |\
                awk '{print $1}' |\
                paste -sd ':')"
              if [[ -n "$wlr_drm_devices" ]]; then
                export WLR_DRM_DEVICES="$wlr_drm_devices"
              fi

              ${nvidiaEnv}
            fi
          '';
        };
      tmux = {
        enable = true;
      };
      wireshark.enable = cfg.enableWireshark;
    };

    fonts = {
      enableDefaultPackages = true;
      # fontDir.enable = true;
      fontconfig = {
        enable = cfg.enableFontConfig;
      };
      packages =
        if cfg.isMinimalSystem then
          [ ]
        else
          (with pkgs; [
            wqy_microhei
            wqy_zenhei
            source-han-sans
            source-han-serif
            arphic-ukai
            arphic-uming
            noto-fonts-cjk-sans
            inconsolata
            ubuntu-classic
            hasklig
            fira-code
            fira-code-symbols
            cascadia-code
            jetbrains-mono
            corefonts
            source-code-pro
            source-sans-pro
            source-serif-pro
            noto-fonts-color-emoji
            lato
            line-awesome
            material-icons
            material-design-icons
            font-awesome
            font-awesome_4
            fantasque-sans-mono
            dejavu_fonts
            terminus_font
          ]);
    };

    nixpkgs =
      let
        cross =
          if cfg.enableAarch64Cross then
            rec {
              crossSystem = (import <nixpkgs> { }).pkgsCross.aarch64-multiplatform.stdenv.targetPlatform;
              localSystem = crossSystem;
            }
          else
            { };
        configAttr = { };
      in
      configAttr // cross;

    hardware = {
      enableAllFirmware = cfg.enableAllFirmware;
      enableRedistributableFirmware = cfg.enableRedistributableFirmware;
      graphics = {
        enable = cfg.enableGraphics;
      };
      bumblebee = {
        enable = cfg.enableBumblebee;
        connectDisplay = true;
      };
      bluetooth = {
        enable = cfg.enableBluetooth;
        powerOnBoot = cfg.enableBluetooth;
      };
      acpilight = {
        enable = cfg.enableAcpilight;
      };
    };

    location = {
      latitude = 39.55;
      longitude = 116.23;
    };

    system = {
      activationScripts = {
        # Diff system changes on switch. Taken from
        # https://github.com/luishfonseca/dotfiles/blob/6193dff46ad05eca77dedba9afbc50443a8b3dd1/modules/upgrade-diff.nix
        diff = {
          supportsDryActivation = true;
          text = ''
            echo ${pkgs.nvd}/bin/nvd --nix-bin-dir=${pkgs.nix}/bin diff /run/current-system "$systemConfig"
            ${pkgs.nvd}/bin/nvd --nix-bin-dir=${pkgs.nix}/bin diff /run/current-system "$systemConfig"
          '';
        };
        # Systemd was specifically patched disallow directories like /usr/local/lib/systemd
        # to function under nixos (to keep purity). I used ansible to deploy some services to nixos
        # (to avoid the split brain).
        bypassSystemdPatch = {
          text = ''
            # Turn on nullglob to avoid literal '*' if directory is empty
            shopt -s nullglob
            files=(/usr/local/lib/systemd/system/*)
            shopt -u nullglob

            if [ ''${#files[@]} -gt 0 ]; then
                echo "Linking ''${#files[@]} systemd files!"
                mkdir -p /run/systemd/system/
                ln -sfn "''${files[@]}" /run/systemd/system/
            else
                echo "No systemd files found."
            fi
          '';
        };
      };
    };

    services = {
      udev = {
        extraRules = cfg.extraUdevRules;
        packages = lib.optionals cfg.enableYubico [ pkgs.yubikey-personalization ];
      };
      blueman = {
        enable = cfg.enableBluetooth;
      };
      pcscd.enable = cfg.enablePcscd;
      fprintd = {
        enable = cfg.enableFprintd;
      };
      vsftpd = {
        enable = cfg.enableVsftpd;
        userlist = [ cfg.owner ];
        userlistEnable = true;
      };
      fcron = {
        enable = cfg.enableFcron;
        maxSerialJobs = 5;
        systab = "";
      };
      chrony = {
        enable = cfg.enableChrony;
        extraConfig = ''
          makestep 0.1 3
        '';
      };
      ntp = {
        enable = !config.services.chrony.enable;
      };
      pipewire = {
        enable = cfg.enablePipewire;
        audio = {
          enable = true;
        };
        alsa = {
          enable = true;
          support32Bit = true;
        };
        pulse = {
          enable = true;
        };
        wireplumber = {
          enable = true;
        };
      };
      restic = {
        backups = lib.optionalAttrs cfg.enableResticBackup (
          let
            restic-exclude-files = pkgs.writeTextFile {
              name = "restic-excluded-files";
              text = ''
                ltximg
                .stversions
                .st folder
                .sync
                .syncthing.*.tmp
                ~syncthing~*.tmp
                .elixir_ls
                *.beam
                _build
                .DS_Store
                _internal_bibisco_projects_db_
                .emacs.d/straight
                *.aux
                *.lof
                *.log
                *.lot
                *.fls
                *.out
                *.toc
                *.fmt
                *.fot
                *.cb
                *.cb2
                .*.lb
                *.dvi
                *.xdv
                *-converted-to.*
                *.bbl
                *.bcf
                *.blg
                *-blx.aux
                *-blx.bib
                *.run.xml
                *.fdb_latexmk
                *.synctex
                *.synctex(busy)
                *.synctex.gz
                *.synctex.gz(busy)
                *.organice-bak
                *.md~
              '';
            };
            go = name: conf: rcloneBackend: backendName: {
              "${name}-${backendName}" = {
                initialize = false;
                passwordFile = "/run/secrets/restic-password";
                repository = "rclone:${rcloneBackend}:restic";
                rcloneConfigFile = "/run/secrets/rclone-config";
                timerConfig = {
                  OnCalendar = "00:05";
                  RandomizedDelaySec = 3600 * 8;
                };
              }
              // conf;
            };
            commonFlags = [
              "-v=3"
              "--no-lock"
              "--exclude-file=${restic-exclude-files}"
            ];
            mkBackup =
              {
                name,
                config,
                enable ? true,
              }:
              lib.optionalAttrs enable (
                go name config "backup-primary" "primary" // go name config "backup-secondary" "secondary"
              );
          in
          builtins.foldl' (acc: e: acc // mkBackup e) { } [
            {
              # Fake restic unit to prune old snapshots.
              # Do not use this on too many hosts, as prune locks the whole repository,
              # it may block normal backups.
              name = "prune";
              enable = cfg.enableResticPrune;
              config = {
                dynamicFilesFrom = ''
                  #! ${pkgs.stdenv.shell}
                  set -euo pipefail
                  file="$CACHE_DIRECTORY/pruneTime";
                  date -R > $file;
                  echo "$file"
                '';
                timerConfig = {
                  OnCalendar = "monthly";
                  RandomizedDelaySec = 3600 * 24 * 7;
                };
                pruneOpts = [
                  "--keep-daily 7 --keep-weekly 5 --keep-monthly 12 --keep-yearly 75"
                ];
                extraBackupArgs = commonFlags;
              };
            }
            {
              # Fake restic unit to do some maintenance work for repo.
              name = "maintenance";
              config = {
                backupPrepareCommand = ''
                  export PATH="${pkgs.restic}/bin:$PATH"
                  # Try to unlock the repo restic frequently exits with the repo remains locked.
                  # This may fail on a racing or before restic is initialized
                  if ! restic unlock >& "$CACHE_DIRECTORY/unlock.log"; then
                      :
                  fi
                  # Simple hack to ensure restic is initialized,
                  # The command take quite a while, so we only run this on file not existing.
                  if ! [[ -f "$CACHE_DIRECTORY/initialized" ]]; then
                      restic snapshots || restic init
                      touch "$CACHE_DIRECTORY/initialized"
                  fi
                '';
                dynamicFilesFrom = ''
                  #! ${pkgs.stdenv.shell}
                  set -euo pipefail
                  file="$CACHE_DIRECTORY/maintainTime";
                  date -R > $file;
                  echo "$file"
                '';
                timerConfig = {
                  OnCalendar = "weekly";
                  RandomizedDelaySec = 3600 * 24 * 7;
                };
                extraBackupArgs = commonFlags;
              };
            }
            {
              name = "vardata";
              config = {
                extraBackupArgs = commonFlags ++ [
                  "--exclude=/postgresql"
                  "--exclude=/vault/logs"
                  "--exclude=/nextcloud-data"
                  "--exclude=/sftpgo/data"
                  "--exclude=/sftpgo/backups"
                ];
                paths = [ "/var/data" ];
              };
            }
            {
              name = "sync";
              config = {
                extraBackupArgs = commonFlags ++ [
                  "--exclude-larger-than=500M"
                  "--exclude=.git"
                ];
                paths = [ "${cfg.syncFolder}" ];
              };
            }
          ]
        );
      };
      resolved = {
        enable = cfg.enableResolved;
        settings = {
          Resolve = {
            DNSSEC = false;
            DNS = cfg.dnsServers;
          };
        };
      };
      openssh = {
        enable = true;
        allowSFTP = true;
        settings = {
          X11Forwarding = cfg.enableSshX11Forwarding;
          GatewayPorts = "yes";
          PermitRootLogin = "yes";
          UseDns = true;
        };
        startWhenNeeded = true;
        extraConfig = builtins.concatStringsSep "\n" (
          [ "Include /etc/ssh/sshd_config.d/*" ]
          ++ (lib.optionals cfg.enableSshPortForwarding [
            ''
              Match User ssh-port-forwarding
                # PermitTunnel no
                # GatewayPorts no
                AllowTcpForwarding yes
                AllowStreamLocalForwarding yes
                X11Forwarding no
                AllowAgentForwarding no
                StreamLocalBindMask 0110
                StreamLocalBindUnlink yes
            ''
          ])
        );
      };
      samba = {
        enable = cfg.enableSamba;
        settings = {
          global = {
            workgroup = "WORKGROUP";
            security = "user";
          };
          owner = {
            comment = "home folder";
            path = cfg.home;
            public = "no";
            writable = "yes";
            printable = "no";
            "create mask" = "0644";
            "force user" = cfg.owner;
            "force group" = "users";
          };
          data = {
            comment = "data folder";
            path = "/data";
            public = "no";
            writable = "yes";
            printable = "no";
            "create mask" = "0644";
            "force user" = cfg.owner;
            "force group" = "users";
          };
        };
      };
      redshift = {
        enable = cfg.enableRedshift;
      };
      avahi = {
        enable = cfg.enableAvahi;
        nssmdns4 = true;

        settings = {
          server = {
            use-ipv6 = false;
            host-name = cfg.avahiHostname;
            deny-interfaces = [
              "virbr0"
              "docker0"
            ];
          };

          publish = {
            "disable-publishing" = false;
            disable-user-service-publishing = false;
            publish-addresses = true;
            publish-hinfo = true;
            publish-workstation = true;
          };
        };
        extraServiceFiles =
          (builtins.foldl'
            (
              a: t:
              a
              // {
                "${t}" = ''
                  <?xml version="1.0" standalone='no'?><!--*-nxml-*-->
                  <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
                  <service-group>
                    <name replace-wildcards="yes">${t} server at %h</name>
                    <service>
                      <type>_${t}._tcp</type>
                      <port>22</port>
                    </service>
                  </service-group>
                '';
              }
            )
            { }
            [
              "ssh"
              "sftp-ssh"
            ]
          )
          // {
            smb = ''
              <?xml version="1.0" standalone='no'?><!--*-nxml-*-->
              <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
              <service-group>
                <name replace-wildcards="yes">samba server at %h</name>
                <service>
                  <type>_smb._tcp</type>
                  <port>445</port>
                </service>
              </service-group>
            '';
          };
      };
      nfs = {
        settings = {
          nfsd = {
            udp = true;
          };
        };
        server = {
          enable = cfg.enableNfs;
        };
      };
      zfs = {
        autoScrub.enable = cfg.enableZfs;

        autoSnapshot = {
          enable = cfg.enableZfs;
          frequent = 8;
          hourly = 24;
          daily = 0;
          weekly = 0;
          monthly = 0;
        };
      };
      syncoid = {
        enable = cfg.enableSyncoid;
        commands = cfg.syncoidCommands;
        localSourceAllow = options.services.syncoid.localSourceAllow.default;
        localTargetAllow = options.services.syncoid.localTargetAllow.default ++ [
          "destroy"
          "dedup"
        ];
        commonArgs = [ "--debug" ];
      };
      sanoid = {
        enable = cfg.enableSanoid;
        datasets = cfg.sanoidDatasets;
      };

      prometheus = {
        enable = cfg.enablePrometheus;
        extraFlags = [
          "--enable-feature=expand-external-labels"
        ]
        ++ (if cfg.enablePrometheusAgent then [ "--enable-feature=agent" ] else [ ]);
        port = cfg.prometheusPort;
        exporters = {
          node = {
            enable = cfg.enablePrometheusExporters;
            extraFlags = [ "--collector.netdev.address-info" ];
            enabledCollectors = [
              "ethtool"
              "interrupts"
              "ksmd"
              "lnstat"
              "logind"
              "network_route"
              "ntp"
              # TODO: perf does not work because of permission
              # node_exporter[3667114]: panic: Couldn't create metrics handler: couldn't create collector: Failed to setup CPU cycle profiler: pid (-1) cpu (0) "permission denied"; Failed to CPU setup instruction profiler: pid (-1) cpu (0) "permission denied"; Failed to setup cache ref profiler: pid (-1) cpu (0) "permission denied"; Failed to setup cache misses profiler: pid (-1) cpu (0) "permission denied"; Failed to setup branch instruction profiler: pid (-1) cpu (0) "permission denied"; Failed to setup branch miss profiler: pid (-1) cpu (0) "permission denied"; Failed to setup bus cycles profiler: pid (-1) cpu (0) "permission denied"; Failed to setup stalled fronted cycles profiler: pid (-1) cpu (0) "no such file or directory"; Failed to setup stalled backend cycles profiler: pid (-1) cpu (0) "no such file or directory"; Failed to setup ref CPU cycles profiler: pid (-1) cpu (0) "permission denied"
              # "perf"
              "processes"
              "qdisc"
              "systemd"
              "wifi"
            ];
          };
          domain = {
            enable = cfg.enablePrometheusExporters;
          };
          systemd = {
            enable = cfg.enablePrometheusExporters;
          };
          smartctl = rec {
            # Devices will be used generate systemd unit DeviceAllow, without which
            # smartctl exporter will fail with permission denied
            enable = cfg.enableSmartctlExporter && devices != [ ];
            devices = cfg.smartctlExporterDevices;
            listenAddress = "127.0.0.1";
          };
          wireguard = {
            enable = cfg.enablePrometheusExporters && cfg.enableWireguard;
          };
          postfix = {
            enable = cfg.enablePrometheusExporters && cfg.enablePostfix;
          };
          blackbox = {
            enable = cfg.enablePrometheusExporters;
            configFile = toYAML "blackbox-config" {
              modules = {
                dns_test = {
                  dns = {
                    ip_protocol_fallback = false;
                    preferred_ip_protocol = "ip4";
                    query_name = "example.com";
                    validate_answer_rrs = {
                      fail_if_matches_regexp = [ "test" ];
                    };
                  };
                  prober = "dns";
                  timeout = "5s";
                };
                http_2xx = {
                  http = null;
                  prober = "http";
                  timeout = "5s";
                };
                # Technically not 3xx
                http_3xx = {
                  http = {
                    valid_status_codes = [
                      301
                      302
                      303
                      304
                      307
                      308
                    ];
                    follow_redirects = false;
                  };
                  prober = "http";
                  timeout = "5s";
                };
                http_404 = {
                  http = {
                    valid_status_codes = [ 404 ];
                  };
                  prober = "http";
                  timeout = "5s";
                };
                http_header_match_origin = {
                  http = {
                    fail_if_header_not_matches = [
                      {
                        allow_missing = false;
                        header = "Access-Control-Allow-Origin";
                        regexp = "(\\*|example\\.com)";
                      }
                    ];
                    headers = {
                      Origin = "example.com";
                    };
                    method = "GET";
                  };
                  prober = "http";
                  timeout = "5s";
                };
                http_post_2xx = {
                  http = {
                    basic_auth = {
                      password = "mysecret";
                      username = "username";
                    };
                    method = "POST";
                  };
                  prober = "http";
                  timeout = "5s";
                };
                icmp_test = {
                  icmp = {
                    preferred_ip_protocol = "ip4";
                  };
                  prober = "icmp";
                  timeout = "5s";
                };
                irc_banner = {
                  prober = "tcp";
                  tcp = {
                    query_response = [
                      { send = "NICK prober"; }
                      { send = "USER prober prober prober :prober"; }
                      {
                        expect = "PING :([^ ]+)";
                        send = "PONG \${1}";
                      }
                      { expect = "^:[^ ]+ 001"; }
                    ];
                  };
                  timeout = "5s";
                };
                pop3s_banner = {
                  prober = "tcp";
                  tcp = {
                    query_response = [ { expect = "^+OK"; } ];
                    tls = true;
                    tls_config = {
                      insecure_skip_verify = false;
                    };
                  };
                };
                smtp_starttls = {
                  prober = "tcp";
                  tcp = {
                    query_response = [
                      { expect = "^220 "; }
                      { send = "EHLO prober\r"; }
                      { expect = "^250-STARTTLS"; }
                      { send = "STARTTLS\r"; }
                      { expect = "^220"; }
                      { starttls = true; }
                      { send = "EHLO prober\r"; }
                      { expect = "^250-AUTH"; }
                      { send = "QUIT\r"; }
                    ];
                  };
                  timeout = "5s";
                };
                ssh_banner = {
                  prober = "tcp";
                  tcp = {
                    query_response = [ { expect = "^SSH-2.0-"; } ];
                  };
                  timeout = "5s";
                };
                tcp_connect = {
                  prober = "tcp";
                  timeout = "5s";
                };
              };
            };
          };
        };
        remoteWrite = [
          {
            url = "https://prometheus-prod-10-prod-us-central-0.grafana.net/api/prom/push";
            basic_auth = {
              password_file = "/run/secrets/prometheus-remote-write-password";
              username = "205817";
            };
          }
        ];
        scrapeConfigs =
          let
            scrape =
              {
                name,
                enable,
                port,
              }:
              lib.optionals enable [
                {
                  job_name = name;
                  static_configs = [
                    {
                      targets = [ "127.0.0.1:${toString port}" ];
                      labels = {
                        nodename = cfg.hostname;
                      };
                    }
                  ];
                }
              ];
            simpleScrape =
              name: with config.services.prometheus.exporters."${name}"; scrape { inherit name enable port; };
          in
          builtins.concatMap simpleScrape [
            "node"
            "wireguard"
            "postfix"
            "postgres"
            "systemd"
            "smartctl"
          ]
          ++ lib.optionals config.services.prometheus.exporters.blackbox.enable (
            let
              go =
                {
                  name,
                  targets,
                  module ? [ "http_2xx" ],
                  enable ? true,
                }:
                lib.optionals enable [
                  {
                    job_name = name;
                    metrics_path = "/probe";
                    params = { inherit module; };
                    relabel_configs = [
                      {
                        source_labels = [ "__address__" ];
                        target_label = "__param_target";
                      }
                      {
                        source_labels = [ "__param_target" ];
                        target_label = "instance";
                      }
                      {
                        replacement = "127.0.0.1:${builtins.toString config.services.prometheus.exporters.blackbox.port}";
                        target_label = "__address__";
                      }
                    ];
                    static_configs = [
                      {
                        inherit targets;
                        labels = {
                          nodename = cfg.hostname;
                        };
                      }
                    ];
                  }
                ];
            in
            builtins.concatMap go [
              {
                name = "blackbox_public_websites";
                targets = [
                  "https://startpage.com"
                  "https://www.baidu.com"
                  "http://neverssl.com"
                ];
              }
              {
                name = "blackbox_edge_proxies";
                module = [ "http_3xx" ];
                targets = builtins.map (p: "http://${p}") cfg.edgeProxyHostnames;
              }
            ]
          )
          ++ lib.optionals config.services.prometheus.exporters.domain.enable [
            {
              job_name = "domain";
              metrics_path = "/probe";
              relabel_configs = [
                {
                  source_labels = [ "__address__" ];
                  target_label = "__param_target";
                }
                {
                  replacement = "127.0.0.1:${builtins.toString config.services.prometheus.exporters.domain.port}";
                  target_label = "__address__";
                }
              ];
              static_configs = [ { targets = [ cfg.mainDomain ]; } ];
            }
          ];
      };

      loki = {
        enable = cfg.enableLoki;
        configuration = {
          auth_enabled = false;
          chunk_store_config = {
            max_look_back_period = "0s";
          };
          compactor = {
            shared_store = "filesystem";
            working_directory = "/var/lib/loki/boltdb-shipper-compactor";
          };
          ingester = {
            chunk_idle_period = "1h";
            chunk_retain_period = "30s";
            chunk_target_size = 1048576;
            lifecycler = {
              address = "127.0.0.1";
              final_sleep = "0s";
              ring = {
                kvstore = {
                  store = "inmemory";
                };
                replication_factor = 1;
              };
            };
            max_chunk_age = "1h";
            max_transfer_retries = 0;
            wal = {
              dir = "/var/lib/loki/wal";
              enabled = true;
            };
          };
          limits_config = {
            reject_old_samples = true;
            reject_old_samples_max_age = "168h";
          };
          ruler = {
            alertmanager_url = "http://localhost:9093";
            enable_api = true;
            ring = {
              kvstore = {
                store = "inmemory";
              };
            };
            rule_path = "/var/lib/loki/rules-temp";
            storage = {
              local = {
                directory = "/var/lib/loki/rules";
              };
              type = "local";
            };
          };
          schema_config = {
            configs = [
              {
                from = "2020-10-24";
                index = {
                  period = "24h";
                  prefix = "index_";
                };
                object_store = "filesystem";
                schema = "v11";
                store = "boltdb-shipper";
              }
            ];
          };
          server = {
            grpc_listen_port = cfg.lokiGrpcPort;
            http_listen_port = cfg.lokiHttpPort;
          };
          storage_config = {
            boltdb_shipper = {
              active_index_directory = "/var/lib/loki/boltdb-shipper-active";
              cache_location = "/var/lib/loki/boltdb-shipper-cache";
              cache_ttl = "24h";
              shared_store = "filesystem";
            };
            filesystem = {
              directory = "/var/lib/loki/chunks";
            };
          };
          table_manager = {
            retention_deletes_enabled = false;
            retention_period = "0s";
          };
        };
      };

      printing = {
        enable = cfg.enablePrinting;
        drivers = [ pkgs.hplip ];
      };
      tailscale = {
        enable = cfg.enableTailScale;
      };
      system-config-printer.enable = cfg.enablePrinting;
      logind = {
        settings.Login = {
          HandleLidSwitchExternalPower = "ignore";
          HandlePowerKey = "suspend";
          RuntimeDirectorySize = "50%";
        };
      };
      postfix = {
        enable = cfg.enablePostfix;
        rootAlias = cfg.owner;
        settings.main = {
          myhostname = cfg.hostname;
          mydomain = "localdomain";
          mydestination = "$myhostname, localhost.$mydomain, localhost";
          mynetworks_style = "host";
          default_transport = "error: outside mail is not deliverable";
        };
      };
      udisks2.enable = cfg.enableUdisks2;
      fail2ban.enable = cfg.enableFail2ban && config.networking.firewall.enable;
      mpd.enable = cfg.enableMpd;
      # mosquitto.enable = true;
      rsyncd.enable = cfg.enableRsyncd;
      flatpak.enable = cfg.enableFlatpak;
      thermald = {
        enable = cfg.enableThermald;
      };
      gnome = {
        gnome-keyring.enable = cfg.enableGnomeKeyring;
      };

      locate = {
        enable = cfg.enableLocate;
        package = pkgs.mlocate;
        interval = "hourly";
        pruneBindMounts = true;
      };

      emacs = {
        # enable = cfg.enableEmacs;
        install = cfg.enableEmacs;
        package = pkgs.emacs;
      };

      syncthing =
        let
          devices = cfg.syncthingDevices;
        in
        {
          enable = cfg.enableSyncthing;
          user = cfg.owner;
          dataDir = cfg.home;
          overrideDevices = false;
          overrideFolders = false;

          settings = {
            defaults = {
              ignores =
                let
                  fileContent = builtins.readFile (../../home/private_dot_stglobalignore);
                  originalLines = lib.splitString "\n" fileContent;
                  # I used # and // to comment lines
                  # because this way I can share the ignore file in git and syncthing.
                  isUseless = x: (lib.hasPrefix "//" x) || (lib.hasPrefix "#" x) || (x == "");
                  fileLines = builtins.filter (x: !(isUseless x)) originalLines;
                  lines = fileLines ++ cfg.syncthingIgnores;
                in
                {
                  inherit lines;
                };
            };

            gui = {
              user = "e";
              # TODO: didn't find way to hide it, but this password has enough entropy.
              password = "$2a$10$20ol/13Gghbqq/tsEkEyGO.kJLgKsz2cJmC4Cccx.0Z1ECSYHO80O";
            };

            inherit devices;

            folders =
              let
                allDevices = builtins.attrNames devices;
                getVersioningPolicy = id: {
                  type = "staggered";
                  # TODO: This does not work. Syncthing seems to be using new schema now.
                  # See https://github.com/syncthing/syncthing/pull/7407
                  # cleanIntervalS = 3600;
                  # fsPath = "${cfg.home}/.cache/syncthing_versioning/${id}";
                  # fsType = "basic";
                  params = {
                    cleanInterval = "3600";
                    maxAge = "315360000";
                  };
                };
                getFolderConfig =
                  {
                    id,
                    enable,
                    excludedDevices,
                    config,
                  }:
                  lib.optionalAttrs enable (
                    {
                      inherit id;
                      devices = lib.subtractLists excludedDevices allDevices;
                      ignorePerms = false;
                      versioning = getVersioningPolicy id;
                    }
                    // config
                  );
              in
              let
                c = builtins.mapAttrs (
                  id: config:
                  getFolderConfig {
                    inherit id;
                    enable = config.enable or true;
                    excludedDevices = config.excludedDevices or [ ];
                    config = builtins.removeAttrs config [
                      "enable"
                      "excludedDevices"
                    ];
                  }
                ) cfg.syncFolders;
              in
              lib.filterAttrs (id: config: config != { }) c;
          };

        };

      # yandex-disk = { enable = cfg.enableYandexDisk; } // yandexConfig;

      greetd = {
        enable = cfg.enableGreetd;
      }
      // lib.optionalAttrs cfg.enableSwayForGreeted {
        settings =
          let
            swayCommand = "systemd-cat -t sway sway";
          in
          {
            initial_session = {
              # Example of debugging sway.
              # user = "fallback";
              # command = "env SWAY_SKIP_SETTING_ENV=1 WLR_RENDERER=vulkan ${swayCommand}";
              user = cfg.owner;
              command = swayCommand;
            };
            default_session = {
              user = "greeter";
              command = "${pkgs.tuigreet}/bin/tuigreet --time --debug --cmd '${swayCommand}'";
            };
          };
      };
      libinput = {
        enable = cfg.enableLibInput;
        touchpad = {
          tapping = true;
          disableWhileTyping = true;
        };
      };
      displayManager = {
        sddm = {
          enable = cfg.enableSddm;
          enableHidpi = cfg.enableHidpi;
          autoNumlock = true;
        };
        gdm = {
          enable = cfg.enableGdm;
        };
      };
      xserver = {
        enable = cfg.enableXserver;
        verbose = lib.mkForce 7;
        autorun = true;
        exportConfiguration = true;
        xkb = {
          layout = "us";
        };
        dpi = cfg.dpi;
        # videoDrivers = [ "dummy" ] ++ [ "intel" ];
        virtualScreen = {
          x = 1200;
          y = 1920;
        };
        xautolock =
          let
            locker = "${pkgs.i3lock}/bin/i3lock";
            killer = "${pkgs.systemd}/bin/systemctl suspend";
            notifier = ''${pkgs.libnotify}/bin/notify-send "Locking in 10 seconds"'';
          in
          {
            inherit locker killer notifier;
            enable = cfg.enableXautolock;
            enableNotifier = true;
            nowlocker = locker;
          };
        # desktopManager.xfce.enable = true;
        # desktopManager.plasma5.enable = true;
        # desktopManager.xfce.enableXfwm = false;
        windowManager = {
          i3 = {
            enable = cfg.enableI3;
          };
        }
        // (lib.optionalAttrs cfg.enableXmonad {
          xmonad = {
            enable = true;
            enableContribAndExtras = true;
            extraPackages =
              haskellPackages: with haskellPackages; [
                xmobar
                # taffybar
                xmonad-contrib
                xmonad-extras
                xmonad-utils
                # xmonad-windownames
                # xmonad-entryhelper
                yeganesh
                libmpd
                dbus
              ];
          };
        });
        displayManager = {
          sessionCommands = cfg.xSessionCommands;
          startx = {
            enable = cfg.enableStartx;
          };
          lightdm = {
            enable = cfg.enableLightdm;
          };
        };
      }
      // (lib.optionalAttrs (cfg.videoDrivers != null) {
        inherit (cfg) videoDrivers;
      });
    };

    xdg = {
      portal = {
        enable = cfg.enableXdgPortal;
        wlr.enable = cfg.enableXdgPortalWlr;
        # gtk portal needed to make gtk apps happy
        extraPortals = [ pkgs.xdg-desktop-portal-gtk ];
      };
    };

    users = builtins.foldl' (a: e: lib.recursiveUpdate a e) { } [
      (lib.optionalAttrs (!cfg.isVagrantBox) {
        users =
          let
            extraGroups = [
              "wheel"
              "cups"
              "video"
              "kvm"
              "libvirtd"
              "systemd-journal"
              "qemu-libvirtd"
              "audio"
              "sysdig"
              "disk"
              "keys"
              "networkmanager"
              "adbusers"
              "docker"
              "wireshark"
              "vboxusers"
              "lp"
              "input"
              "mlocate"
              "postfix"
            ]
            ++ [ config.security.tpm2.tssGroup ];
          in
          {
            "${cfg.owner}" = {
              createHome = true;
              inherit extraGroups;
              group = cfg.ownerGroup;
              home = cfg.home;
              isNormalUser = true;
              uid = cfg.ownerUid;
              shell = if cfg.enableZSH then pkgs.zsh else pkgs.bash;
              initialHashedPassword = "$6$eE6pKPpxdZLueg$WHb./PjNICw7nYnPK8R4Vscu/Rw4l5Mk24/Gi4ijAsNP22LG9L471Ox..yUfFRy5feXtjvog9DM/jJl82VHuI1";
              openssh.authorizedKeys.keys = cfg.privilegedKeys;
              linger = true;
            };
          };
        groups = {
          "${cfg.ownerGroup}" = {
            gid = cfg.ownerGroupGid;
          };
        };
      })
      {
        users = {
          root = {
            openssh.authorizedKeys.keys = cfg.privilegedKeys;
          };
        };
      }
      (lib.optionalAttrs cfg.enableKeyd {
        groups = {
          keyd = { };
        };
      })
      (lib.optionalAttrs cfg.enableFallbackAccount {
        users = {
          # Fallback user when "${cfg.owner}" encounters problems
          fallback = {
            group = "fallback";
            createHome = true;
            isNormalUser = true;
            useDefaultShell = true;
            initialHashedPassword = "$6$nstJFDdZZ$uENeWO2lup09Je7UzVlJpwPlU1SvLwzTrbm/Gr.4PUpkKUuGcNEFmUrfgotWF3HoofVrGg1ENW.uzTGT6kX3v1";
            openssh.authorizedKeys.keys = cfg.privilegedKeys;
          };
        };
        groups = {
          fallback = {
            name = "fallback";
          };
        };
      })
      (lib.optionalAttrs cfg.enableSshPortForwarding {
        users = {
          ssh-port-forwarding = {
            group = cfg.ownerGroup;
            createHome = true;
            isNormalUser = true;
            shell = "${pkgs.coreutils}/bin/echo";
            openssh.authorizedKeys.keys = cfg.privilegedKeys;
          };
        };
      })
    ];

    containers =
      let
        normalizeHostname = hostname: builtins.replaceStrings [ "_" ] [ "-" ] hostname;
      in
      {
        "wired-${normalizeHostname cfg.hostname}" = {
          privateNetwork = true;
          autoStart = cfg.enableContainerWired;
          extraFlags = [
            "--network-zone=wired"
          ];
          config = {
            systemd.network.enable = cfg.enableSystemdNetworkd;
            networking.useHostResolvConf = false;
            services.resolved.settings.Resolve.FallbackDNS = [
              "223.6.6.6"
              "119.29.29.29"
            ];
            system.stateVersion = cfg.systemStateVersion;
          };
        };
      };

    virtualisation = {
      libvirtd = {
        enable = cfg.enableLibvirtd;
      };
      virtualbox.host = {
        # enable = cfg.enableVirtualboxHost;
        enableExtensionPack = cfg.enableVirtualboxHost;
        # enableHardening = false;
      };
      waydroid = {
        enable = cfg.enableWaydroid;
      };
      podman = {
        enable = cfg.enablePodman;
        dockerCompat = cfg.replaceDockerWithPodman;
        extraPackages = if (cfg.enableZfs) then [ pkgs.zfs ] else [ ];
      };
    };

    # powerManagement = {
    #   enable = true;
    #   cpuFreqGovernor = "ondemand";
    # };

    systemd =
      let
        notify-systemd-unit-failures =
          let
            name = "notify-systemd-unit-failures";
          in
          {
            "${name}@" = {
              description = "notify systemd unit failures with mailutils";
              serviceConfig = {
                Type = "oneshot";
                ExecStart = ''
                  ${pkgs.bash}/bin/bash -c "${pkgs.mailutils}/bin/mail --set=noASKCC --subject 'Systemd unit %i failed' ${cfg.owner} < /dev/null"
                '';
              };
            };
          };
      in
      (builtins.foldl' (a: e: lib.recursiveUpdate a e) { } [
        {
          settings.Manager = {
            DefaultLimitNOFILE = "8192:524288";
            DefaultTimeoutStopSec = "10s";
          };

          tmpfiles = {

            rules = [
              "d /root/.cache/trash - root root 30d"
              "d /root/.local/share/Trash - root root 30d"
              "d ${cfg.home}/.cache/trash - ${cfg.owner} ${cfg.ownerGroup} 30d"
              "d ${cfg.home}/.local/share/Trash - ${cfg.owner} ${cfg.ownerGroup} 30d"
            ]
            ++ [
              # This directory lies in /, which should never be snapshotted.
              # We use this directory to store large files as these files might never be deleted
              # if they are snapshotted. See also https://serverfault.com/questions/293009/zfs-removing-files-from-snapshots
              "d /nosnapshot/${cfg.owner} - ${cfg.owner} ${cfg.ownerGroup} -"
              # sftpman
              "d /mnt/sshfs 0700 ${cfg.owner} ${cfg.ownerGroup} -"
              # rclone
              "d /mnt/rclone 0700 ${cfg.owner} ${cfg.ownerGroup} -"
            ]
            ++ [
              "d /var/data/warehouse - ${cfg.owner} ${cfg.ownerGroup} -"
            ]
            ++ [
              "d /usr/local/bin 0755 root root - -"
              "d /local/bin 0755 root root - -"
              "d /local/lib 0755 root root - -"
              "d /local/jdks 0755 root root - -"

              "L+ /bin/bash - - - - ${pkgs.bash}/bin/bash"
              "L+ /bin/env - - - - ${pkgs.coreutils}/bin/env"
            ]
            ++ (lib.optionals cfg.enableJava (
              # --- JDK Symlinks (jdks) ---
              map (jdk: "L+ /local/jdks/${jdk} - - - - ${pkgs.${jdk}.home}") cfg.linkedJdks
            ))
            # --- GCC Libs (cclibs) ---
            ++ (map (file: "L+ /local/lib/${builtins.baseNameOf file} - - - - ${file}") (
              builtins.attrNames (builtins.readDir "${pkgs.gcc.cc.lib}/lib")
            ));
          };
        }

        {
          user = {
            extraConfig = ''
              # Disable memory accounting so that make systemd not to kill all processes in user session/scope.
              # https://github.com/systemd/systemd/issues/25376#issuecomment-1366931619
              DefaultMemoryAccounting=no
            '';
          };
        }

        # Failed to build protobuf, nodejs, llvm etc. Disable it for now.
        {
          oomd = {
            enable = false;
          };
        }

        {
          services =
            notify-systemd-unit-failures
            // (mergeOptionalConfigs [
              {
                enable = cfg.enableWireguard;
                config = (
                  let
                    interfaces = builtins.attrNames config.networking.wg-quick.interfaces;
                  in
                  builtins.foldl' (
                    acc: e:
                    acc
                    // {
                      "wg-quick-${e}" = {
                        path = [
                          pkgs.gawk
                          pkgs.iptables
                          pkgs.bash
                          pkgs.gost
                        ];
                      };
                    }
                  ) { } interfaces
                );
              }
              {
                enable = cfg.enableAvahi;
                config = {
                  "avahi-daemon" = {
                    serviceConfig = {
                      # Avahi daemon seems to be not publishing  _workstation._tcp on start up.
                      # If it is the case, we try to restart it, because manually restarting it works.
                      Restart = "always";
                      ExecStartPost = "${pkgs.writeShellScript "maybe-restart-avahi" ''
                        for i in $(seq 1 4); do
                            if avahi-browse --parsable --resolve --terminate _workstation._tcp | grep ';127.0.0.1;'; then
                                exit 0
                            else
                                sleep "$i"
                            fi
                        done
                        exit 1
                      ''}";
                    };
                  };
                };
              }
              {
                enable = cfg.enablePrometheus;
                config = {
                  "prometheus" = {
                    serviceConfig = {
                      EnvironmentFile = "/run/secrets/prometheus-env";
                    };
                  };
                };
              }
            ]);
        }

        (
          let
            name = "syncoid-cleanup";
          in
          {
            services."${name}" = {
              enable = cfg.enableSyncoid;
              description = "Clean up syncoid snapshots";
              path = [
                pkgs.zfs
                pkgs.gawk
                pkgs.findutils
              ];
              requires = [ "local-fs.target" ];

              script = ''
                set -euo pipefail
                zfs list -t snapshot -s creation | awk '/@syncoid_${cfg.hostname}/ {print $1}' | head -n -20 | xargs --no-run-if-empty --verbose -n 1 zfs destroy
              '';
              serviceConfig = {
                Type = "oneshot";
              };
            };

            timers."${name}" = {
              enable = cfg.enableSyncoid;
              wantedBy = [ "default.target" ];
              after = [ "local-fs.target" ];
              timerConfig = {
                OnCalendar = "weekly";
                RandomizedDelaySec = 3600 * 12;
                Unit = "${name}.service";
              };
            };
          }
        )

        {
          services = lib.optionalAttrs cfg.enableKeyd {
            keyd = {
              description = "key remapping daemon";
              wantedBy = [ "default.target" ];
              requires = [ "local-fs.target" ];
              after = [ "local-fs.target" ];
              serviceConfig = {
                Type = "simple";
                ExecStart = "${pkgs.keyd}/bin/keyd";
              };
            };
          };
        }

      ])
      // {
        network = {
          networks."40-bluetooth" =
            let
              # The wireless interface metric on nixos is 1025.
              # We set the bluetooth interface to a higher value.
              RouteMetric = 2000;
            in
            {
              matchConfig = {
                Type = "bluetooth";
              };
              networkConfig = {
                DHCP = "yes";
                IPv6PrivacyExtensions = "kernel";
              };
              extraConfig = ''
                [DHCPv4]
                RouteMetric=${builtins.toString RouteMetric}

                [IPv6AcceptRA]
                RouteMetric=${builtins.toString RouteMetric}
              '';
            };
        };
      }
      // {
        user = builtins.foldl' (a: e: lib.recursiveUpdate a e) { } [
          { services = notify-systemd-unit-failures; }
        ];
      };

    nix = {
      inherit (cfg) buildMachines distributedBuilds;
      package = pkgs.nixVersions.stable;
      extraOptions = "experimental-features = nix-command flakes";
      settings = {
        sandbox = true;
        trusted-users = [
          "root"
          cfg.owner
          "@wheel"
        ];
        max-jobs = cfg.maxJobs;
        builders-use-substitutes = true;
        build-cores = cfg.buildCores;
        binary-caches = [ "https://mirrors.tuna.tsinghua.edu.cn/nix-channels/store" ];
        binary-cache-public-keys = [ ];
        auto-optimise-store = true;
      };
      gc = {
        automatic = true;
        # Aoid auto gc on startup.
        # Sometimes I try to build something unsuccessfully, and
        # nix gced the partial result. This is undesirable.
        # Note this effectively means that auto gc will never run,
        # I keep my machine running in the evening.
        dates = "2:15";
        persistent = false;
        randomizedDelaySec = "1h";
        options = "--delete-older-than 60d";
      };
      optimise = {
        automatic = true;
        # It is better that optimise comes after gc.
        dates = [ "3:45" ];
      };

      registry.infra.to = {
        type = "path";
        path = "${cfg.home}/Workspace/infra";
      };
      registry.infra-readonly.flake = inputs.self;
      registry.infra-nixpkgs.flake = inputs.nixpkgs;
      registry.infra-nixpkgs-stable.flake = inputs.nixpkgs-stable;
      registry.infra-nixpkgs-unstable.flake = inputs.nixpkgs-unstable;
    };

    boot = {
      binfmt = { inherit (cfg) emulatedSystems; };
      loader = {
        generationsDir = {
          enable = cfg.enableGenerationsDir;
          copyKernels = true;
        };
        efi = {
          canTouchEfiVariables = cfg.efiCanTouchEfiVariables;
        };
        grub = {
          enable = cfg.enableGrub;
          copyKernels = true;
          efiSupport = true;
          efiInstallAsRemovable = !cfg.efiCanTouchEfiVariables;
          enableCryptodisk = true;
          useOSProber = true;
          zfsSupport = cfg.enableZfs;
        };
        systemd-boot = {
          enable = cfg.enableSystemdBoot;
          configurationLimit = 25;
        };
      };
      tmp = {
        cleanOnBoot = true;
      };
      supportedFilesystems = {
        zfs = cfg.enableZfs;
      };
      zfs = {
        package = lib.mkIf cfg.enableZfsUnstable pkgs.zfs_unstable;
        forceImportRoot = false;
      };
      crashDump = {
        enable = cfg.enableCrashDump;
      };
      initrd = {
        network = {
          enable = true;
          ssh =
            let
              f = impure.sshAuthorizedKeys;
              authorizedKeys =
                cfg.authorizedKeys
                ++ (lib.optionals (builtins.pathExists f) (
                  builtins.filter (x: x != "") (pkgs.lib.splitString "\n" (builtins.readFile f))
                ));
              hostKeys = builtins.filter (x: builtins.pathExists x) [ /run/secrets/initrd_ssh_host_ed25519_key ];
            in
            {
              inherit authorizedKeys hostKeys;
              enable = cfg.enableBootSSH && authorizedKeys != [ ] && hostKeys != [ ];
            };
        };
      };
    };
  };
}
