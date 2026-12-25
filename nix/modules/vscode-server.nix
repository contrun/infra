{
  inputs,
  ...
}:
{
  imports = [ (import inputs.nixos-vscode-server) ];
  services.vscode-server.enable = true;
}
