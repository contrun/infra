{
  pkgs,
  ...
}:
{
  prefs.legacy = {
    homeManagerStateVersion = "22.05";
    installHomePackages = true;
    enableKdeConnect = true;
    enableHomeManagerUnison = true;
    enableHomeManagerRcloneBisync = true;
    enableHomeManagerRcloneSync = true;
    enableHomeManagerRcloneMount = true;
    enableHomeManagerRcloneServe = true;
  };
  prefs.emacs.enable = true;
  home.packages = with pkgs; [ mediamtx ];
  home.username = "e";
  home.homeDirectory = "/home/e";
  programs.obs-studio = {
    enable = true;
    plugins = with pkgs.obs-studio-plugins; [
      wlrobs
      obs-pipewire-audio-capture
    ];
  };
}
