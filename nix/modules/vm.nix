{
  config,
  pkgs,
  lib,
  hostname,
  ...
}:
let
  vmConfigs = {
    bigvm = {
      module =
        {
          lib,
          ...
        }:
        {
          fileSystems."/" = {
            label = "nixos";
            fsType = "ext4";
            autoResize = true;
          };

          swapDevices = [ ];

          nix.settings.max-jobs = lib.mkDefault 8;
        };
      imageSize = "50G";
    };
  };
  vmConfig = vmConfigs."${hostname}" or null;
in
if vmConfig != null then
  let
    toplevel = config.system.build.toplevel;
    db = pkgs.closureInfo { rootPaths = [ toplevel ]; };
    rootfs = config.fileSystems."/";

    # TMPDIR="$PWD/tmp" $(nix build '.#nixosConfigurations.bigvm.config.system.build.mkImageScript' --json | jq -r '.[].outputs.out')
    mkImageScript = pkgs.writeShellScript "nixos-image-builder" ''
      set -xeu
      export TERM=dumb
      export HOME="$TMPDIR/home"
      export ROOT="$TMPDIR/root"
      export NIX_STATE_DIR="$TMPDIR/state"
      export OUT_IMAGE="''${OUT_IMAGE:-$TMPDIR/nixos.img}"
      ${pkgs.nix}/bin/nix-store --load-db < ${db}/registration
      ${pkgs.nix}/bin/nix copy --no-check-sigs --to "$ROOT" ${toplevel}
      ${pkgs.nix}/bin/nix-env --store "$ROOT" -p "$ROOT/nix/var/nix/profiles/system" --set ${toplevel}
      ${pkgs.fakeroot}/bin/fakeroot ${pkgs.libguestfs-with-appliance}/bin/guestfish -vx -N "$OUT_IMAGE=fs:${rootfs.fsType}:${vmConfig.imageSize}" -m /dev/sda1 << EOT
      set-label /dev/sda1 ${rootfs.label}
      copy-in "$ROOT/nix" /
      mkdir-mode /etc 0755
      command "/nix/var/nix/profiles/system/activate"
      command "/nix/var/nix/profiles/system/bin/switch-to-configuration boot"
      EOT
    '';
  in
  {
    imports = [ vmConfig.module ];
    boot.loader.grub.device = lib.mkForce "/dev/sda";

    # nix build '.#nixosConfigurations.bigvm.config.system.build.mkImage'
    system.build.image = pkgs.runCommandNoCC "nixos.img" { } ''
      OUT_IMAGE="$out" ${mkImageScript}
    '';

    system.build.mkImageScript = mkImageScript;
  }
else
  { }
