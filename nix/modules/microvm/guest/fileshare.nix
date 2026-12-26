{
  config,
  lib,
  ...
}:

let
  hostCfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmLib = hostCfg.lib;

  enabledFileshareVms = builtins.filter (vm: vm.enable && vm.fileshare.enable) (
    builtins.attrValues hostCfg.vms
  );

  mkFileshareGuest =
    vmCfg:
    let
      fs = vmCfg.fileshare;
    in
    {
      microvm = {
        shares = [
          {
            proto = "virtiofs";
            tag = "shared-data";
            source = fs.sharedDir;
            mountPoint = "/srv/share";
            readOnly = false;
          }
        ];

        volumes = [
          {
            image =
              if vmCfg.name == "fileshare" then "fileshare-var.img" else "${vmCfg.name}-fileshare.img";
            label = vmLib.mkVolumeLabel (
              if vmCfg.name == "fileshare" then "fileshare-var" else "${vmCfg.name}-fs"
            );
            mountPoint = "/var";
            size = fs.varVolumeSize;
          }
        ];
      };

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
    };
in
{
  options.prefs.microvmIsolation = {
    exposeFileshareToLan = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Forward SMB (445/tcp) from host LAN interface into the default `fileshare` MicroVM. Override per instance via `vms.<name>.fileshare.exposeToLan` and `lanPort`.";
    };

    # Extend `vms.<name>` with typed, discoverable `fileshare.*` role options.
    # Instantiate separate isolated shares cleanly, e.g.:
    #   prefs.microvmIsolation.vms.fileshare-media.fileshare = {
    #     enable = true;
    #     sharedDir = "/var/lib/microvms/fileshare-media/shared";
    #   };
    vms = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          let
            isDefault = name == "fileshare";
          in
          {
            options.fileshare = {
              enable = lib.mkEnableOption "isolated Samba SMB3 / vsftpd file sharing role";

              sharedDir = lib.mkOption {
                type = lib.types.str;
                default = "/var/lib/microvms/${name}/shared";
                description = "Host directory mounted at `/srv/share` inside this MicroVM.";
              };

              varVolumeSize = lib.mkOption {
                type = lib.types.ints.positive;
                default = 2048;
                description = "Persistent ext4 volume size (in MiB) mounted at `/var`.";
              };

              exposeToLan = lib.mkOption {
                type = lib.types.bool;
                default = if isDefault then hostCfg.exposeFileshareToLan else false;
                description = "Forward SMB from the host LAN interface into this MicroVM.";
              };

              lanPort = lib.mkOption {
                type = lib.types.port;
                default = 445;
                description = "Host LAN TCP port forwarded to port 445 inside this MicroVM when `exposeToLan = true`.";
              };
            };

            config = lib.mkIf config.fileshare.enable {
              roles = [ "fileshare" ];
              description = lib.mkDefault "fileshare (Samba SMB3 / vsftpd isolation)";
              autostart = lib.mkDefault false;
              vcpu = lib.mkDefault 2;
              mem = lib.mkDefault 1024;
              user = lib.mkDefault "share";
              isolated = lib.mkDefault true;
              wgRole = lib.mkDefault "client";
              useProxy = lib.mkDefault false;
              guestModules = [ (mkFileshareGuest config) ];
            };
          }
        )
      );
    };
  };

  config = {
    # Default single `fileshare` instance.
    prefs.microvmIsolation.vms.fileshare.fileshare.enable = lib.mkDefault true;

    networking.nat.forwardPorts = lib.mkIf hostCfg.enable (
      lib.concatMap (
        vm:
        let
          fs = vm.fileshare;
        in
        lib.optionals fs.exposeToLan [
          {
            sourcePort = fs.lanPort;
            proto = "tcp";
            destination = "${vm.ip}:445";
          }
        ]
      ) enabledFileshareVms
    );

    systemd.tmpfiles.rules = lib.mkIf hostCfg.enable (
      map (
        vm: "d ${vm.fileshare.sharedDir} 0770 ${legacy.owner} ${legacy.ownerGroup} -"
      ) enabledFileshareVms
    );

    environment.systemPackages = lib.mkIf hostCfg.enable (
      lib.concatMap (
        vm: lib.optional (vm.roles != [ ] && builtins.head vm.roles == "fileshare") (vmLib.vmCtl vm.name)
      ) enabledFileshareVms
    );
  };
}
