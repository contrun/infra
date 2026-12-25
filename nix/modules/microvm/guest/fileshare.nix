{
  config,
  lib,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  vmCfg = cfg.vms.fileshare;
  vmLib = cfg.lib;
in
{
  options.prefs.microvmIsolation.exposeFileshareToLan = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Forward SMB (445/tcp) from host LAN interface into the fileshare MicroVM. Disabled by default for laptop safety.";
  };

  config = lib.mkMerge [
    {
      prefs.microvmIsolation.vms.fileshare = {
        description = lib.mkDefault "fileshare (Samba SMB3 / vsftpd isolation)";
        autostart = lib.mkDefault false;
        vcpu = lib.mkDefault 2;
        mem = lib.mkDefault 1024;
        hostOctet = lib.mkDefault 10;
        user = lib.mkDefault "share";
        useProxy = lib.mkDefault false;
        dependsOn = lib.mkDefault (
          lib.optional (cfg.wgProxy.enable && (vmCfg.useProxy || vmCfg.proxyOnly)) "netproxy"
        );
      };
    }

    (lib.mkIf (cfg.enable && vmCfg.enable) {
      # -----------------------------------------------------------------------
      # fileshare: Isolates high-CVE LAN file daemons (Samba SMB3 + vsftpd)
      #   Replaces bare-metal Samba/NFS/vsftpd on host. On-demand (autostart=false)
      #   and serves ONLY a dedicated shared directory (never /home/e).
      # -----------------------------------------------------------------------
      microvm.vms.fileshare = {
        pkgs = vmLib.guestPkgs;
        inherit (vmCfg) autostart;

        config = lib.mkMerge [
          (vmLib.mkBaseGuest {
            inherit vmCfg;
            extraShares = [
              {
                proto = "virtiofs";
                tag = "shared-data";
                source = "/var/lib/microvms/fileshare/shared";
                mountPoint = "/srv/share";
                readOnly = false;
              }
            ];
            extraVolumes = [
              {
                image = "fileshare-var.img";
                label = "fileshare-var";
                mountPoint = "/var";
                size = 2048;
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
                  comment = "Isolated MicroVM file share";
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

      networking.nat.forwardPorts = lib.optionals cfg.exposeFileshareToLan [
        {
          sourcePort = 445;
          proto = "tcp";
          destination = "${vmCfg.ip}:445";
        }
      ];

      systemd.tmpfiles.rules = [
        "d /var/lib/microvms/fileshare/shared 0770 ${legacy.owner} ${legacy.ownerGroup} -"
      ];

      environment.systemPackages = [ (vmLib.vmCtl "fileshare") ];
    })
  ];
}
