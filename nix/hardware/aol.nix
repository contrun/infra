{
  config,
  lib,
  modulesPath,
  ...
}:

{
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  nixpkgs.hostPlatform = "x86_64-linux";

  boot.initrd.availableKernelModules = [
    "xhci_pci"
    "thunderbolt"
    "vmd"
    "nvme"
    "usbhid"
    "usb_storage"
    "sd_mod"
    "sdhci_pci"
  ];
  # Fix nvidia-offload not working
  # See https://discourse.nixos.org/t/nvidia-drivers-not-loading/40913
  boot.initrd.kernelModules = [
    "nvidia"
    "i915"
    "nvidia_modeset"
    "nvidia_uvm"
    "nvidia_drm"
  ];
  boot.kernelModules = [ "kvm-intel" ];
  boot.extraModulePackages = [ ];

  boot.loader.grub.devices = [
    "/dev/disk/by-id/nvme-eui.e8238fa6bf530001001b444a49fc6399"
    "/dev/disk/by-id/nvme-eui.e8238fa6bf530001001b448b4b8ff5da"
  ];

  fileSystems."/" = {
    device = "rpool/ROOT/nixos";
    fsType = "zfs";
  };

  fileSystems."/nix" = {
    device = "rpool/NIX/nix";
    fsType = "zfs";
  };

  fileSystems."/var" = {
    device = "rpool/VAR/var";
    fsType = "zfs";
  };

  fileSystems."/home" = {
    device = "rpool/HOME/home";
    fsType = "zfs";
  };

  fileSystems."/tmp" = {
    device = "rpool/TMP/tmp";
    fsType = "zfs";
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-uuid/AB92-AD35";
    fsType = "vfat";
  };

  fileSystems."/boot1" = {
    device = "/dev/disk/by-uuid/AB93-7964";
    fsType = "vfat";
  };

  swapDevices = [ ];

  # Enables DHCP on each ethernet and wireless interface. In case of scripted networking
  # (the default) this is the recommended approach. When using systemd-networkd it's
  # still possible to use this option, but it's recommended to use it in conjunction
  # with explicit per-interface declarations with `networking.interfaces.<interface>.useDHCP`.
  networking.useDHCP = lib.mkDefault true;
  # networking.interfaces.eno2.useDHCP = lib.mkDefault true;
  # networking.interfaces.wlo1.useDHCP = lib.mkDefault true;

  services.xserver.videoDrivers = [
    "modesetting"
    "displaylink"
    "nvidia"
  ];

  powerManagement.cpuFreqGovernor = lib.mkDefault "powersave";

  hardware = {
    cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
  };
}
