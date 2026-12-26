{
  config,
  lib,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmLib = cfg.lib;

  resolveSettings =
    vmCfg:
    let
      s = vmCfg.settings;
      isDefault = vmCfg.name == "fileshare";
    in
    {
      sharedDir = s.sharedDir or "/var/lib/microvms/${vmCfg.name}/shared";
      varVolumeSize = s.varVolumeSize or 2048;
      exposeToLan = s.exposeToLan or (if isDefault then cfg.exposeFileshareToLan else false);
      lanPort = s.lanPort or 445;
    };
in
{
  options.prefs.microvmIsolation.exposeFileshareToLan = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Forward SMB (445/tcp) from host LAN interface into the default `fileshare` MicroVM. Override per instance via `settings.exposeToLan` and `settings.lanPort`.";
  };

  config = {
    # Reusable `fileshare` profile: isolates high-CVE LAN file daemons (Samba SMB3 + vsftpd).
    # Instantiate separate isolated shares cleanly, e.g.:
    #   prefs.microvmIsolation.vms.fileshare-media = {
    #     profile = "fileshare";
    #     settings.sharedDir = "/var/lib/microvms/fileshare-media/shared";
    #   };
    prefs.microvmIsolation.profiles.fileshare = {
      defaults = {
        description = "fileshare (Samba SMB3 / vsftpd isolation)";
        autostart = false;
        vcpu = 2;
        mem = 1024;
        user = "share";
        isolated = true;
        wgRole = "client";
        useProxy = false;
      };

      mkGuest =
        { vmCfg }:
        let
          s = resolveSettings vmCfg;
        in
        {
          pkgs = vmLib.guestPkgs;
          inherit (vmCfg) autostart;

          config = lib.mkMerge [
            (vmLib.mkBaseGuest {
              inherit vmCfg;
              extraShares = [
                {
                  proto = "virtiofs";
                  tag = "shared-data";
                  source = s.sharedDir;
                  mountPoint = "/srv/share";
                  readOnly = false;
                }
              ];
              extraVolumes = [
                {
                  image = "${vmCfg.name}-var.img";
                  label = vmLib.mkVolumeLabel "${vmCfg.name}-var";
                  mountPoint = "/var";
                  size = s.varVolumeSize;
                }
              ];
            })
            (vmLib.mkWgProxyClient vmCfg)
            {
              users.users.${vmCfg.user} = {
                isNormalUser = true;
                uid = vmLib.ownerUid;
                group = "users";
                openssh.authorizedKeys.keys = vmLib.sshKeys;
              };

              services.samba = {
                enable = true;
                openFirewall = true;
                settings = {
                  global = {
                    workgroup = "WORKGROUP";
                    security = "user";
                    "server min protocol" = "SMB3_00";
                    "smb encrypt" = "required";
                    "map to guest" = "never";
                    "disable netbios" = "yes";
                    "smb ports" = "445";
                  };
                  share = {
                    comment = "Isolated MicroVM file share (${vmCfg.name})";
                    path = "/srv/share";
                    public = "no";
                    writable = "yes";
                    printable = "no";
                    "create mask" = "0644";
                    "force user" = vmCfg.user;
                    "force group" = "users";
                  };
                };
              };

              services.vsftpd = {
                enable = true;
                localUsers = true;
                writeEnable = true;
                chrootlocalUser = true;
                allowWriteableChroot = true;
                localRoot = "/srv/share";
                userlist = [ vmCfg.user ];
                userlistEnable = true;
              };

              networking.firewall.allowedTCPPorts = [
                21
                22
                445
              ];
            }
          ];
        };
    };

    # Default single `fileshare` instance (inherits all defaults from `profiles.fileshare`).
    prefs.microvmIsolation.vms.fileshare.profile = lib.mkDefault "fileshare";

    networking.nat.forwardPorts = lib.mkIf cfg.enable (
      lib.concatMap (
        vm:
        let
          s = resolveSettings vm;
        in
        lib.optionals s.exposeToLan [
          {
            sourcePort = s.lanPort;
            proto = "tcp";
            destination = "${vm.ip}:445";
          }
        ]
      ) (builtins.filter (vm: vm.enable && vm.profile == "fileshare") (builtins.attrValues cfg.vms))
    );

    systemd.tmpfiles.rules = lib.mkIf cfg.enable (
      map (
        vm: "d ${(resolveSettings vm).sharedDir} 0770 ${legacy.owner} ${legacy.ownerGroup} -"
      ) (builtins.filter (vm: vm.enable && vm.profile == "fileshare") (builtins.attrValues cfg.vms))
    );

    environment.systemPackages = lib.mkIf cfg.enable (
      map (vm: vmLib.vmCtl vm.name) (
        builtins.filter (vm: vm.enable && vm.profile == "fileshare") (builtins.attrValues cfg.vms)
      )
    );
  };
}
