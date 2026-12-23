{
  config,
  lib,
  pkgs,
  prefs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  swayCommand = "systemd-cat -t sway sway";

  # Preserve functional user groups from common.nix while stripping root-equivalent
  # `disk` (raw block device R/W) and `docker` groups.
  hardenedExtraGroups = [
    "wheel"
    "cups"
    "video"
    "kvm"
    "libvirtd"
    "systemd-journal"
    "qemu-libvirtd"
    "audio"
    "sysdig"
    "keys"
    "networkmanager"
    "adbusers"
    "wireshark"
    "vboxusers"
    "lp"
    "input"
    "mlocate"
    "postfix"
    config.security.tpm2.tssGroup
  ];
in
{
  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # Disable bare-metal root daemons that have been migrated to MicroVMs or expose
      # unnecessary attack surface on a roaming laptop.
      (lib.mkIf cfg.disableLegacyHostDaemons {
        services.samba.enable = lib.mkForce false;
        services.nfs.server.enable = lib.mkForce false;
        services.vsftpd.enable = lib.mkForce false;
        virtualisation.waydroid.enable = lib.mkForce false;

        # Eliminate cups-browsed RCE vector and keep CUPS strictly localhost-only.
        services.printing = {
          browsing = lib.mkForce false;
          listenAddresses = lib.mkForce [ "127.0.0.1:631" ];
        };
      })

      # Require authentication on boot instead of passwordless Sway auto-login.
      (lib.mkIf cfg.disableAutoLogin {
        services.greetd.settings = lib.mkForce {
          default_session = {
            user = "greeter";
            command = "${pkgs.tuigreet}/bin/tuigreet --time --debug --cmd '${swayCommand}'";
          };
        };
      })

      # Remove root-equivalent groups (`disk`, `docker`) from the desktop user.
      (lib.mkIf cfg.dropPrivilegedUserGroups {
        users.users.${prefs.owner}.extraGroups = lib.mkForce hardenedExtraGroups;
      })

      # Host firewall, SSH lockdown, and kernel sysctl hardening.
      (lib.mkIf cfg.hardenHost {
        networking.firewall = {
          enable = lib.mkForce true;
          # Loose rpfilter is required so Tailscale and VPN return traffic work cleanly.
          checkReversePath = "loose";
          filterForward = true;

          # Keep Tailscale mesh access working; do NOT trust microbr0 (VMs cannot initiate
          # connections to the host).
          trustedInterfaces = [ "tailscale0" ];

          # Only open minimal host ports needed for laptop UX.
          allowedTCPPorts = [
            22000 # Syncthing
          ];
          allowedUDPPorts = [
            config.services.tailscale.port
            22000 # Syncthing QUIC
            21027 # Syncthing discovery
          ];
          allowedTCPPortRanges = [
            {
              from = 1714;
              to = 1764;
            } # KDE Connect
          ];
          allowedUDPPortRanges = [
            {
              from = 1714;
              to = 1764;
            } # KDE Connect
          ];
        };

        services.openssh.settings = {
          PermitRootLogin = lib.mkForce "no";
          PasswordAuthentication = lib.mkDefault false;
          GatewayPorts = lib.mkForce "no";
        };

        boot.kernel.sysctl = {
          "kernel.kptr_restrict" = lib.mkForce 2;
          "kernel.dmesg_restrict" = lib.mkDefault 1;
          "kernel.perf_event_paranoid" = lib.mkForce 2;
          "kernel.unprivileged_bpf_disabled" = lib.mkDefault 1;
          "net.ipv4.conf.all.route_localnet" = lib.mkForce 0;
          "net.ipv4.conf.default.route_localnet" = lib.mkForce 0;
        };
      })
    ]
  );
}
