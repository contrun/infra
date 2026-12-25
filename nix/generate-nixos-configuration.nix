{
  hostname,
  system,
  inputs,
  nixpkgsConfig,
  ...
}:
let
  moduleArgs = {
    inherit
      inputs
      hostname
      system
      nixpkgsConfig
      ;
  };

  readModulesDir =
    path:
    let
      entries = builtins.readDir path;
      files = builtins.concatLists (
        builtins.map (
          name:
          let
            fullPath = path + "/${name}";
            type = entries.${name};
          in
          if type == "directory" then
            readModulesDir fullPath
          else if type == "regular" && (builtins.match ".*\\.nix$" name != null) then
            [ fullPath ]
          else
            [ ]
        ) (builtins.attrNames entries)
      );
    in
    files;
in
{
  "${hostname}" = (inputs.nixpkgs.lib.nixosSystem) {
    modules =
      (readModulesDir ./modules)
      ++ (
        let
          paths = [
            (./hosts + "/${hostname}.nix")
            (./hardware + "/${hostname}.nix")
          ];
        in
        builtins.filter builtins.pathExists paths
      );

    specialArgs = moduleArgs;
  };
}
