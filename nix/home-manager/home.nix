{
  config,
  pkgs,
  lib,
  inputs,
  ...
}:
let
  cfg = config.prefs.legacy;

  jupyterPkg = pkgs.python3.withPackages (
    ps: with ps; [
      ipykernel
      jupyter-lsp
      jupyterlab
    ]
  );
  getPkg =
    attrset: path:
    builtins.foldl' (
      acc: x: if acc ? ${x} then acc.${x} else lib.warn "Package ${path} does not exists" null
    ) attrset (pkgs.lib.splitString "." path);

  getPackages = list: (builtins.filter (x: x != null) (builtins.map (x: getPkg pkgs x) list));

  allPackages = builtins.foldl' (
    acc: collection: acc ++ (builtins.map (pkg: pkg) collection.packages)
  ) [ ] (if cfg.installHomePackages then packageCollection else [ ]);

  packageCollection = [
    {
      name = "command line tools (preferred)";
      priority = 48;
      packages = getPackages [ "parallel" ];
    }
    {
      name = "command line tools (unstable)";
      priority = 48;
      packages = getPackages [ ];
    }
    {
      name = "command line tools";
      priority = 50;
      packages = getPackages [
        "bash-completion"
        "zsh-completions"
        "nushell"
        "fish"
        "sdcv"
        "ranger"
        "rename"
        "ripgrep"
        "file"
        "ack"
        "patch"
        # "doxygen"
        # "libxslt"
        # "xmlto"
        # Conflicting with parallel
        # "moreutils"
        "nnn"
        "glib"
        "broot"
        "navi"
        "ncdu"
        "links2"
        "curl"
        "unrar"
        "bzip2"
        "mc"
        "most"
        "pstree"
        "yaft"
        "st"
        "ltrace"
        "strace"
        "uftrace"
        "mtr"
        "lynx"
        "elinks"
        "wget"
        "w3m-full"
        "ueberzug"
        "wgetpaste"
        "tmux"
        "zellij"
        "traceroute"
        "tree"
        # sl
        "fbterm"
        "fortune"
        "fpp"
        "fzf"
      ];
    }
    {
      name = "development tools (more preferred)";
      priority = 38;
      packages = getPackages [
        # "myPackages.python"
      ];
    }
    {
      name = "development tools (preferred)";
      priority = 39;
      packages = getPackages [
        "gdb"
        "gcc"
        # "glibc"
        "scala_3"
        # "hadoop_3_1"
        # "kubernetes"
        "gnumake"
        # "opencl-headers"
      ];
    }
    {
      name = "development tools";
      priority = 40;
      packages =
        getPackages [
          "gnumake"
          "cmake"
          "meson"
          "just"
          "ninja"
          "bear"
          "rustup"
          "nil"
          "pyright"
          "cargo-edit"
          "cargo-xbuild"
          "cargo-update"
          "cargo-generate"
          "racket"
          "myPackages.ruby"
          "zeal"
          "vagrant"
          "shellcheck"
          # "zig"
          "stdmanpages"
          "astyle"
          "caddy"
          "flyway"
          "insomnia"
          # "bruno"
          # "myPackages.idris"
          # "myPackages.agda"
          # "myPackages.elba"
          "protobuf"
          # "capnproto"
          "gflags"
          "chezmoi"
          "direnv"
          "bubblewrap"
          "firejail"
          "rdbtools"
          "meld"
          "ccache"
          # "llvmPackages_latest.clang"
          # "llvmPackages_latest.lld"
          # > warning: creating dangling symlink `/nix/store/mip5hldyn294yn3lbl9ai2wyfjay9mm4-home-manager-path//lib/python3.9/site-packages/lldb/lldb-argdumper' -> `/nix/store/1s0zx2inw572iz5rh3cyjmg4q64vdrmv-lldb-12.0.1/lib/python3.9/site-packages/lldb/lldb-argdumper' -> `../../../../../../../build/lldb-12.0.1.src/build/bin/lldb-argdumper'
          # > warning: creating dangling symlink `/nix/store/mip5hldyn294yn3lbl9ai2wyfjay9mm4-home-manager-path//lib/python3.9/site-packages/lldb/_lldb.so' -> `/nix/store/1s0zx2inw572iz5rh3cyjmg4q64vdrmv-lldb-12.0.1/lib/python3.9/site-packages/lldb/_lldb.so' -> `../../../liblldb.so'
          # > error: collision between `/nix/store/n1jsmd24bgl1k8d68plmr8zpj8kc7pdq-lldb-12.0.1-lib/lib/python3.9/site-packages/lldb/_lldb.so' and dangling symlink `/nix/store/1s0zx2inw572iz5rh3cyjmg4q64vdrmv-lldb-12.0.1/lib/python3.9/site-packages/lldb/_lldb.so'
          # "llvmPackages_latest.lldb"
          # "llvmPackages_latest.llvm"
          "clang-tools"
          "clang-analyzer"
          # "xmlstarlet"
          "nasm"
          "sqlitebrowser"
          "sqlite"
          "mitscheme"
          "guile"
          "emacs"
          "myPackages.magit"
          "myPackages.magitc"
          "mu"
          "yq-go"
          "dhall"
          "rlwrap"
          "git-revise"
          "git-crypt"
          "git-lfs"
          "gitFull"
          "dysk"
          "git-absorb"
          "hub"
          "gh"
          "lab"
          "tig"
          "pre-commit"
          "git-extras"
          "git-hub"
          "git-annex"
          "git-subrepo"
          "diff-so-fancy"
          "b4"
          "vscode"
          "ostree"
          # "postman"
          # "jetbrains.idea-ultimate"
          # "jetbrains.clion"
          # "jetbrains.webstorm"
          # "jetbrains.datagrip"
          # "jetbrains.goland"
          # "jetbrains.pycharm-professional"
          # "androidStudioPackages.dev"
          "gnum4"
          "clinfo"
          "ocl-icd"
          # "cudatoolkit"
          "syslinux"
          "rr"
          "gdbgui"
          # "pwndbg"
          "valgrind"
          "wabt"
          "hexyl"
          "fd"
          "trash-cli"
          "bat"
          "delta"
          "difftastic"
          "hyperfine"
          "procs"
          "pastel"
          "tokei"
          "starship"
          "atuin"
          # "watchexec"
          "zoxide"
          "kmon"
          "bandwhich"
          "grex"
          "bingrep"
          "xxd"
          "dhex"
          "yj"
          "eza"
          "delve"
          "pkg-config"
          "autoconf"
          "libtool"
          "autogen"
          "geany"
          "cdrkit"
          "gettext"
          "glances"
          "distcc"
          "remake"
          "cntr"
          "docker"
          "docker-compose"
          "buildkit"
          "binwalk"
          "python3Packages.xdot"
          "binutils"
          "bison"
          "tealdeer"
          "cht-sh"
          "automake"
          "assh"
          "ssh-import-id"
          # "openssh"
          "myPackages.ssh"
          "myPackages.mosh"
          "myPackages.ssho"
          "myPackages.mosho"
          "eternal-terminal"
          "sshpass"
          # "dfeet"
          "axel"
          "neovim-remote"
          "colordiff"
          "jq"
          "jless"
          "rq"
          "bundix"
          "buildah"
          "ansible"
          "solargraph"
          "tree-sitter"
          "lua-language-server"
          "luaformatter"
          "dockerfile-language-server"
          "bash-language-server"
          "typescript-language-server"
          "sqlint"
          "sbt-extras"
          # "clojure-lsp"
          # "julia"
          # "graalvm8"
          "metals"
          "omnisharp-roslyn"
          "so"
          # "myPackages.almond"
          # "myPackages.jupyter"
          "shfmt"
          "pkg-config"
          # "gcc.cc.lib"
          "zlib"
          # "cryptopp"
          "stress-ng"
          "expat"
          "mkcert"
        ]
        ++ (if cfg.enableHomeManagerJupyter then [ jupyterPkg ] else [ ]);
    }
    {
      name = "multimedia";
      priority = 60;
      packages = getPackages [
        "gifsicle"
        # "gimp"
        "ncpamixer"
        "maim"
        # "pavucontrol"
        "exiftool"
        "flac"
        "mpc"
        "ncmpcpp"
        "shntool"
        "sox"
        "pamixer"
        "imv"
        "cmus"
        "radiotray-ng"
        # "rhythmbox"
        "mplayer"
        "yewtube"
        # "python3Packages.subliminal"
        "sxiv"
        # "vlc"
        "pyradio"
        "mpd"
        "exiv2"
      ];
    }
    {
      name = "network tools (preferred)";
      priority = 24;
      packages = getPackages [ ];
    }
    {
      name = "network tools";
      priority = 25;
      packages = getPackages [
        "httpie"
        "xh"
        # "wireshark"
        "termshark"
        "nmap"
        "masscan"
        "zmap"
        "slirp4netns"
        # "squid"
        "proxychains"
        "speedtest-cli"
        "privoxy"
        "badvpn"
        "connect"
        "conntrack-tools"
        "tor"
        # "resilio-sync"
        "iperf"
        "gperf"
        "mitmproxy"
        "ettercap"
        "redsocks"
        "wget"
        "asciidoctor"
        "you-get"
        "uget"
        "udptunnel"
        "wireguard-tools"
        "irssi"
        # "chromium"
        # "ungoogled-chromium"
        "ferdium"
        "aria2"
        "tinc"
        "tcpdump"
        "geoipWithDatabase"
        "syncthing"
        "strongswan"
        "stunnel"
        "gost"
        "v2ray"
        "simplescreenrecorder"
        "slop"
        "smartmontools"
        "soapui"
        "inetutils"
        "socat"
        "neomutt"
        "thunderbird"
        "mu"
        "vivaldi"
        "firefox"
        "tridactyl-native"
        "brotab"
        "buku"
        "sshuttle"
      ];
    }
    {
      name = "system (preferred)";
      priority = 18;
      packages = getPackages [ "e2fsprogs" ];
    }
    {
      name = "system";
      priority = 20;
      packages = getPackages [
        # "myPackages.nur-combined.repos.kalbasit.nixify"
        "udiskie"
        "acpi"
        "winetricks"
        "wineWow64Packages.waylandFull"
        "usbutils"
        "powertop"
        "fail2ban"
        "udisks"
        "samba"
        "nixpkgs-review"
        "nix-prefetch-scripts"
        "nix-prefetch-github"
        "pulsemixer"
        "pavucontrol"
        "pciutils"
        "ntfs3g"
        "parted"
        "mtools"
        "gnupg"
        "gptfdisk"
        "at"
        "gitRepo"
        "coreutils-prefixed"
        "sxhkd"
        "mimeo"
        "libsecret"
        "libsystemtap"
        "gnome-keyring"
        "libgnome-keyring"
        "seahorse"
        "mlocate"
        "htop"
        "bottom"
        "iotop"
        "inotify-tools"
        "noti"
        # "ntfy"
        "apprise"
        "input-leap"
        "gnutls"
        "iw"
        "lsof"
        "dmenu"
        "dmidecode"
        "bind"
        "ldns"
        "bridge-utils"
        "dnstracer"
        # doublecmd-gtk2
        "dunst"
        "f2fs-tools"
        "codeblocks"
        "efibootmgr"
        "linuxHeaders"
        "cryptsetup"
        "picom"
        "btrbk"
        "exfat"
      ];
    }
    {
      name = "document";
      priority = 45;
      packages = getPackages [
        "bibtool"
        # "calibre"
        "ebook_tools"
        "proselint"
        "myPackages.hunspell"
        "myPackages.aspell"
        "pdfgrep"
        "gnumeric"
        "texlab"
        # "mupdf"
        "graphviz"
        "gnuplot"
        "goldendict-ng"
        "zathura"
        # "sioyek"
        "qpdfview"
        "koreader"
        "abiword"
        "zile"
        "freemind"
        "xmind"
        "papis"
        # "k2pdfopt"
        # "beamerpresenter"
        "pdftk"
        # "jfbview"
        # "jfbpdf"
        "djvulibre"
      ];
    }
    {
      name = "utilities (preferred)";
      priority = 34;
      packages = getPackages [ "elfutils" ];
    }
    {
      name = "utilities";
      priority = 35;
      packages = getPackages [
        "aha"
        "libuchardet"
        "recode"
        "maim"
        "unison"
        "unionfs-fuse"
        "p7zip"
        "xarchiver"
        "lz4"
        "zip"
        "xclip"
        "kdePackages.kdeconnect-kde"
        "localsend"
        "asciinema"
        "pcmanfm"
        "thunar"
        "android-file-transfer"
        "qalculate-gtk"
        "bc"
        "go-2fa"
        "tectonic"
        "patchelf"
        "libelf"
        "libusb1"
        "cachix"
        "barcode"
        "bitlbee"
        "calcurse"
        "castget"
        "catfish"
        # ccat
        # cfv
        "cheat"
        # cower
        # d-feet
        "dialog"
        # dictd
        "diffutils"
        # emms
        "entr"
        "evtest"
        "xwd"
        "fakeroot"
        # fbgrab
        "fbida"
        "fdupes"
        "figlet"
        # finch
        "findutils"
        "flex"
        # gaupol
        "groff"
        "gv"
        "gvfs"
        "bindfs"
        "proot"
        "hamster"
        "hashdeep"
        "haveged"
        "hdparm"
        "hwinfo"
        "lshw"
        "icdiff"
        "iftop"
        "flamegraph"
        "inferno"
        "pprof"
        "ifuse"
        "inetutils"
        "iputils"
        "jp2a"
        "libgnome-keyring"
        "libinput"
        "libinput-gestures"
        "lolcat"
        "copyq"
        "rbw"
        "keepassxc"
        "mkpasswd"
        "scrot"
        "flameshot"
        "mcabber"
        "mdadm"
        # "mongodb"
        "mujs"
        "multitail"
        # "myPackages.helix"
        "helix"
        "neovim"
        "neovide"
        # "rnix-lsp"
        "ntp"
        "pastebinit"
        # "peek"
        "plan9port"
        "pngquant"
        "procps"
        "pv"
        "pwgen"
        "pwsafe"
        "qdirstat"
        "qpdf"
        "qrencode"
        "zbar"
        "rmlint"
        "rofi"
        "rsibreak"
        # "scite"
        "screenkey"
        # seahorse
        "speedcrunch"
        "ssh-to-pgp"
        "x11vnc"
        "tigervnc"
        "wayvnc"
        # "remmina"
        "rsync"
        "rclone"
        "restic"
        "fuse-overlayfs"
        "gnutar"
        "zstd"
        "gzip"
        "gnugrep"
        "gnused"
        "sd"
        "gawk"
        "dos2unix"
        "subdl"
        "espeak"
        "synapse"
        "sysfsutils"
        "sysstat"
        "tabbed"
        "vit"
        "dstask"
        "tcl"
        "foot"
        "wezterm"
        "ghostty"
        "texinfo"
        "tk"
        # "unoconv"
        "unzip"
        "urlscan"
        "viewnior"
        "watson"
        "workrave"
      ];
    }
  ];
in
{
  # Legacy options migrated from nix/prefs.nix for nix/home-manager/home.nix.
  # Options here will be gradually extracted into standalone modules under nix/home-manager/.
  options.prefs.legacy = {
    homeManagerStateVersion = lib.mkOption {
      type = lib.types.str;
      default = "21.05";
      description = "Home Manager stateVersion.";
    };

    installHomePackages = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to install the full Home Manager package collection.";
    };

    extraOutputsToInstall = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra package outputs to install in Home Manager.";
    };

    enableKdeConnect = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable KDE Connect user service.";
    };

    enableHomeManagerSyncthing = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable Syncthing user service in Home Manager.";
    };

    enableHomeManagerTailScale = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable user-space Tailscale daemon in Home Manager.";
    };

    enableHomeManagerUnison = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable Unison file sync user service.";
    };

    enableHomeManagerRcloneServe = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable rclone serve user service.";
    };

    enableHomeManagerRcloneMount = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable rclone mount user service.";
    };

    enableHomeManagerRcloneSync = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable rclone sync user service.";
    };

    enableHomeManagerRcloneBisync = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable rclone bisync user service.";
    };

    enableHomeManagerWayvnc = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable headless Sway and wayvnc user services.";
    };

    enableHomeManagerJupyter = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable JupyterLab user service and package.";
    };

    enableHomeManagerGost = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable gost tunnel user service.";
    };

    enableHomeManagerCloudflared = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable cloudflared tunnel user service.";
    };

    enableHomeManagerXdgPortal = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to enable XDG desktop portal in Home Manager.";
    };
  };

  config = {
    programs = {
      direnv = {
        enable = true;
        nix-direnv.enable = true;
      };
      mpv = with pkgs; {
        enable = true;
        scripts =
          with mpvScripts;
          lib.mkIf stdenv.hostPlatform.isLinux [
            autosub
            autosubsync-mpv
            mpris
            mpvacious
            skipsilence
            quality-menu
            reload
            uosc
            thumbfast
            sponsorblock
          ];
      };
    };

    services = {
      kdeconnect = {
        enable = cfg.enableKdeConnect;
      };
      syncthing = {
        enable = cfg.enableHomeManagerSyncthing;
      };
    };

  systemd.user =
    let
      # Copied from https://github.com/NixOS/nixpkgs/blob/634141959076a8ab69ca2cca0f266852256d79ee/nixos/modules/services/editors/emacs.nix#L91
      # set-environment is needed for some environment variables.
      # We use /etc/set-environment as the config config.system.build.setEnvironment is nixos config, not home-manager config.
      importEnvironmentForCommand =
        command:
        let
          script = pkgs.writeShellApplication {
            name = "import-environment";
            text = ''
              if [[ -f /etc/set-environment ]]; then
                  # shellcheck disable=SC1091
                  source /etc/set-environment;
              fi
              exec "$@"
            '';
          };
        in
        "${script} ${command}";
      getRclonePassword =
        with pkgs;
        let
          name = "get-rclone-password";
          p = writeShellApplication {
            inherit name;
            text = ''
              set -euo pipefail
              bws secret get 3b3ca859-97eb-486b-829b-b20a010a7747 | jq -r '.value'
            '';
            runtimeInputs = [
              bws
              jq
            ];
          };
        in
        "${p}/bin/${name}";
      # Never leave an unencrypted config file on disk.
      createRcloneConfig =
        with pkgs;
        let
          name = "create-rclone-config";
          p = writeShellApplication {
            inherit name;
            text = ''
              set -euo pipefail
              bws secret get f9876fcd-2545-43d4-be09-b401012a679a | jq -r '.value' > "$RCLONE_CONFIG"
            '';
            runtimeInputs = [
              bws
              jq
            ];
          };
        in
        "${p}/bin/${name}";
    in
    builtins.foldl' (a: e: lib.recursiveUpdate a e) { } [
      (
        let
          name = "tailscaled";
        in
        lib.optionalAttrs cfg.enableHomeManagerTailScale {
          services.${name} = {
            Unit = {
              Description = "user space tailscale daemon";
              After = [ "network.target" ];
            };
            Install = {
              WantedBy = [ "default.target" ];
            };
            Service = {
              RuntimeDirectory = name;
              StateDirectory = name;
              NoNewPrivileges = true;
              ExecStart = ''
                ${pkgs.tailscale}/bin/tailscaled --statedir=''${STATE_DIRECTORY} --socket=''${RUNTIME_DIRECTORY}/${name}.sock --port=0 --tun=userspace-networking --verbose 5
              '';
            };
          };
        }
      )

      (
        let
          name = "unison@";

        in
        lib.optionalAttrs cfg.enableHomeManagerUnison {
          services.${name} = {
            Unit = {
              Description = "Unison file sync";
              After = [
                "network-online.target"
                "network.target"
              ];
              Wants = [ "network-online.target" ];
              # Disable start limit.
              # https://unix.stackexchange.com/questions/289629/systemd-restart-always-is-not-honored
              StartLimitIntervalSec = 0;
            };
            Install = {
              WantedBy = [ "default.target" ];
              DefaultInstance = "default";
            };
            Service =
              let
                commonArgs = "-sshargs='-i %h/.ssh/id_ed25519_unison'";
              in
              {
                TimeoutStartSec = "infinity";
                Restart = "always";
                # Exponential backoff for the restart.
                RestartSteps = 20;
                RestartMaxDelaySec = 3600;
                # watch and repeat parameter can't handle non-existent folders.
                # So we have to run unison without watch and repeat first.
                ExecStartPre = "-${pkgs.unison}/bin/unison ${commonArgs} %i";
                ExecStart = "${pkgs.unison}/bin/unison ${commonArgs} -watch=true -repeat=watch %i";
                Environment = [
                  "SSH_ASKPASS_REQUIRE=never"
                  ''
                    PATH=${
                      lib.makeBinPath [
                        pkgs.rsync
                        pkgs.openssh
                      ]
                    }
                  ''
                ];
              };
          };
        }
      )

      (
        let
          name = "rclone-serve@";
        in
        lib.optionalAttrs cfg.enableHomeManagerRcloneServe {
          services.${name} = {
            Unit = {
              Description = "rclone serve";
              After = [
                "network-online.target"
                "network.target"
              ];
              Wants = [ "network-online.target" ];
            };
            Install = {
              WantedBy = [ "default.target" ];
              DefaultInstance = "default";
            };
            Service = {
              ExecStart = "${pkgs.rclone}/bin/rclone serve $RCLONE_SERVE_PROTOCOL $RCLONE_SERVE_REMOTE $RCLONE_SERVE_ARGS";
              Environment = [
                "RCLONE_CONFIG=%T/%n.config"
                "RCLONE_PASSWORD_COMMAND=${getRclonePassword}"
                "RCLONE_SERVE_ARGS="
                "RCLONE_SERVE_PROTOCOL=%i"
                "RCLONE_SERVE_REMOTE=%i:"
              ];
              EnvironmentFile = [
                "-%h/.config/rclone/env"
                "-%h/.config/rclone/serve.env"
                "-%h/.config/rclone/serve.%i.env"
              ];
              PrivateTmp = true;
            };
          };
        }
      )

      (
        let
          name = "rclone-mount@";
        in
        lib.optionalAttrs cfg.enableHomeManagerRcloneMount {
          services.${name} = {
            Unit = {
              Description = "rclone mount";
              After = [
                "network-online.target"
                "network.target"
              ];
              Wants = [ "network-online.target" ];
            };
            Install = {
              WantedBy = [ "default.target" ];
              DefaultInstance = "default";
            };
            Service = {
              TimeoutStartSec = "infinity";
              ExecStartPre = [
                "${createRcloneConfig}"
                ''${pkgs.coreutils}/bin/mkdir -p "$RCLONE_MOUNT_TARGET"''
              ];
              ExecStart = "${pkgs.rclone}/bin/rclone mount $RCLONE_MOUNT_ARGS $RCLONE_MOUNT_SOURCE $RCLONE_MOUNT_TARGET";
              ExecStop =
                let
                  umount = pkgs.writeShellScript "umount" ''
                    fusermount3 -u "$RCLONE_MOUNT_TARGET"
                  '';
                in
                "${umount}";
              Environment = [
                "RCLONE_CONFIG=%T/%n.config"
                "RCLONE_PASSWORD_COMMAND=${getRclonePassword}"
                "RCLONE_MOUNT_SOURCE=mount:%I"
                "RCLONE_MOUNT_TARGET=%I"
                "RCLONE_MOUNT_ARGS="
                # rclone requires fusemount3, which in turn needs setuid root to work.
                # On Ubuntu, fusemount3 lies in /usr/bin/fusemount3
                # On NixOS, fusemount3 lies in /run/wrappers/bin/fusemount3
                ''
                  PATH=/run/wrappers/bin:/usr/sbin:/usr/bin
                ''
              ];
              EnvironmentFile = [
                "-%h/.config/rclone/env"
                "-%h/.config/rclone/mount.env"
                "-%h/.config/rclone/mount.%I.env"
              ];
              # On, Ubuntu, using PrivateTmp will cause rclone mount fail with
              # mount helper error: fusermount3: mount failed: Permission denied
              # Fatal error: failed to mount FUSE fs: fusermount: exit status 1
              # PrivateTmp = true;
            };
          };
        }
      )

      (
        let
          name = "rclone-sync@";
        in
        lib.optionalAttrs cfg.enableHomeManagerRcloneSync {
          services.${name} =
            let
              # Convert the gitignore files to a rcloneignore file
              script = builtins.path {
                name = "convert-gitignore-to-rcloneignore";
                path = ../../home/dot_bin/executable_convert-gitignore-to-rcloneignore.sh;
              };
              defaultIgnore = builtins.path {
                name = "rcloneignore";
                path = ../../home/dot_config/rclone/dot_rcloneignore;
              };
            in
            {
              Unit = {
                Description = "rclone sync";
                After = [
                  "network-online.target"
                  "network.target"
                ];
                Wants = [ "network-online.target" ];
              };
              Install = {
                WantedBy = [ "default.target" ];
                DefaultInstance = "default";
              };
              Service = {
                TimeoutStartSec = "infinity";
                ExecStartPre = [
                  "${createRcloneConfig}"
                  "${script} %I"
                ];
                ExecStart = "${pkgs.rclone}/bin/rclone sync --filter-from ${defaultIgnore} --filter-from %h/%I/.rcloneignore $RCLONE_SYNC_ARGS $RCLONE_SYNC_SOURCE $RCLONE_SYNC_TARGET";
                Environment = [
                  "RCLONE_CONFIG=%T/%n.config"
                  "RCLONE_PASSWORD_COMMAND=${getRclonePassword}"
                  "RCLONE_SYNC_SOURCE=%I"
                  "RCLONE_SYNC_TARGET=sync:/%I"
                  "RCLONE_SYNC_ARGS='--verbose --checksum --metadata'"
                  ''
                    PATH=${
                      lib.makeBinPath [
                        pkgs.bash
                        pkgs.coreutils
                        pkgs.findutils
                        pkgs.gawk
                        pkgs.gnugrep
                        pkgs.gnused
                      ]
                    }
                  ''
                ];
                EnvironmentFile = [
                  "-%h/.config/rclone/env"
                  "-%h/.config/rclone/sync.env"
                  "-%h/.config/rclone/sync.%I.env"
                ];
                PrivateTmp = true;
              };
            };
        }
      )

      (
        let
          name = "rclone-bisync@";
        in
        lib.optionalAttrs cfg.enableHomeManagerRcloneBisync {
          services.${name} =
            let
              # Convert the gitignore files to a rcloneignore file
              script = builtins.path {
                name = "convert-gitignore-to-rcloneignore";
                path = ../../home/dot_bin/executable_convert-gitignore-to-rcloneignore.sh;
              };
              defaultIgnore = builtins.path {
                name = "rcloneignore";
                path = ../../home/dot_config/rclone/dot_rcloneignore;
              };
            in
            {
              Unit = {
                Description = "rclone bisync";
                After = [
                  "network-online.target"
                  "network.target"
                ];
                Wants = [ "network-online.target" ];
              };
              Install = {
                WantedBy = [ "default.target" ];
                DefaultInstance = "default";
              };
              Service = {
                TimeoutStartSec = "infinity";
                ExecStartPre = [
                  "${createRcloneConfig}"
                  "${script} %I"
                ];
                ExecStart = "${pkgs.rclone}/bin/rclone bisync --filter-from ${defaultIgnore} --filter-from %h/%I/.rcloneignore $RCLONE_BISYNC_ARGS $RCLONE_BISYNC_SOURCE $RCLONE_BISYNC_TARGET";
                Environment = [
                  "RCLONE_CONFIG=%T/%n.config"
                  "RCLONE_PASSWORD_COMMAND=${getRclonePassword}"
                  "RCLONE_BISYNC_SOURCE=%I"
                  "RCLONE_BISYNC_TARGET=bisync:/%I"
                  "RCLONE_BISYNC_ARGS='--verbose --checksum --metadata'"
                  ''
                    PATH=${
                      lib.makeBinPath [
                        pkgs.bash
                        pkgs.coreutils
                        pkgs.findutils
                        pkgs.gawk
                        pkgs.gnugrep
                        pkgs.gnused
                      ]
                    }
                  ''
                ];
                EnvironmentFile = [
                  "-%h/.config/rclone/env"
                  "-%h/.config/rclone/bisync.env"
                  "-%h/.config/rclone/bisync.%I.env"
                ];
                PrivateTmp = true;
              };
            };
        }
      )

      (lib.optionalAttrs cfg.enableHomeManagerWayvnc (
        let
          env = [
            "WAYLAND_DISPLAY=wayland-1"
            "XDG_SESSION_TYPE=wayland"
            "XDG_CURRENT_DESKTOP=sway"
            "WLR_BACKENDS=headless"
            "WLR_RENDERER=pixman"
            "WLR_NO_HARDWARE_CURSORS=1"
            "WLR_LIBINPUT_NO_DEVICES=1"
          ];
        in
        {
          services.wayvnc = {
            Unit = {
              Description = "wayvnc";
              After = [
                "network-online.target"
                "network.target"
              ];
              Wants = [ "network-online.target" ];
            };
            Install = {
              WantedBy = [ "default.target" ];
            };
            Service = {
              ExecStartPre = "${pkgs.coreutils}/bin/sleep 3";
              ExecStart = "${pkgs.wayvnc}/bin/wayvnc";
              Environment = env;
            };
          };

          services.sway-headless = {
            Unit = {
              Description = "headless sway";
              After = [
                "network-online.target"
                "network.target"
              ];
              Wants = [ "network-online.target" ];
            };
            Install = {
              WantedBy = [ "default.target" ];
            };
            Service =
              let
                sway = pkgs.writeShellApplication {
                  name = "sway";
                  text = ''
                    # https://discourse.nixos.org/t/how-to-add-path-into-systemd-user-home-manager-service/31623
                    # No good way to add nix-profie/bin to the PATH
                    export PATH=${
                      lib.makeBinPath [
                        pkgs.sway
                        pkgs.foot
                        pkgs.dunst
                        pkgs.bemenu
                        pkgs.swaybg
                        pkgs.wlrctl
                        pkgs.i3status-rust
                        pkgs.fcitx5
                      ]
                    }:$HOME/.nix-profile/bin:$PATH
                    exec ${pkgs.sway}/bin/sway "$@"
                  '';
                };
              in
              {
                ExecStart = "${sway}/bin/sway --unsupported-gpu";
                ExecReload = ''
                  ${pkgs.sway}/bin/swaymsg reload
                '';
                Environment = env;
              };
          };
        }
      ))

      (
        let
          name = "jupyter";
        in
        lib.optionalAttrs cfg.enableHomeManagerJupyter {
          services.${name} = {
            Unit = {
              Description = "jupyter notebooks";
              After = [
                "network-online.target"
                "network.target"
              ];
              Wants = [ "network-online.target" ];
              # Disable start limit.
              # https://unix.stackexchange.com/questions/289629/systemd-restart-always-is-not-honored
              StartLimitIntervalSec = 0;
            };
            Install = {
              WantedBy = [ "default.target" ];
              DefaultInstance = "default";
            };
            Service =
              let
                configName = "jupyter_lab_config.py";
                execName = "jupyter-lab";
                jupyter = pkgs.writeShellApplication {
                  name = execName;
                  text = ''
                    # https://discourse.nixos.org/t/how-to-add-path-into-systemd-user-home-manager-service/31623
                    # No good way to add nix-profie/bin to the PATH
                    export PATH="${
                      pkgs.lib.makeBinPath [
                        jupyterPkg
                        pkgs.bash
                        pkgs.uv
                      ]
                    }:$HOME/.nix-profile/bin:$PATH"
                    exec ${jupyterPkg}/bin/jupyter-lab "$@"
                  '';
                };
                jupyterLabConfig = pkgs.writeTextFile {
                  name = configName;
                  text = ''
                    # This config file should be a valid python script
                    import os
                    import json
                    notebooks_dir = os.environ.get('NOTEBOOKS_DIR')
                    if notebooks_dir:
                      c.NotebookApp.root_dir = notebooks_dir
                    if 'ALLOW_REMOTE_ACCESS' in os.environ:
                      c.ServerApp.allow_remote_access = json.loads(os.environ['ALLOW_REMOTE_ACCESS'].lower())
                  '';
                };
              in
              {
                Restart = "always";
                RestartSteps = 20;
                RestartMaxDelaySec = 3600;
                ExecStart = "${jupyter}/bin/${execName} --no-browser --config ${jupyterLabConfig}";
                Environment = [
                  "NOTEBOOKS_DIR=%h/Workspace/notebooks"
                  "ALLOW_REMOTE_ACCESS=true"
                  # Used by jupyter lab itself
                  "JUPYTER_PORT=8899"
                  # JUPYTER_TOKEN=mynotebooktoken
                ];
                EnvironmentFile = [ "-%h/.config/${name}/env" ];
              };
          };
        }
      )

      (
        let
          name = "gost";
          unitName = "${name}@";
          p =
            with pkgs;
            writeShellApplication {
              inherit name;
              text = ''
                set -euo pipefail
                # shellcheck disable=SC2086
                exec gost $GOST_ARGS
              '';
              runtimeInputs = [ gost ];
            };
        in
        lib.optionalAttrs cfg.enableHomeManagerGost {
          services.${unitName} = {
            Unit = {
              Description = "gost tunnel";
              After = [
                "network-online.target"
                "network.target"
              ];
              Wants = [ "network-online.target" ];
              # Disable start limit.
              # https://unix.stackexchange.com/questions/289629/systemd-restart-always-is-not-honored
              StartLimitIntervalSec = 0;
            };
            Install = {
              WantedBy = [ "default.target" ];
              DefaultInstance = "default";
            };
            Service = {
              Restart = "always";
              RestartSteps = 20;
              RestartMaxDelaySec = 3600;
              ExecStart = "${p}/bin/gost";
              EnvironmentFile = [ "-%h/.config/${name}/%i.env" ];
            };
          };
        }
      )

      (
        let
          name = "cloudflared@";
        in
        lib.optionalAttrs cfg.enableHomeManagerCloudflared {
          services.${name} = {
            Unit = {
              Description = "cloudflared tunnel";
              After = [
                "network-online.target"
                "network.target"
              ];
              Wants = [ "network-online.target" ];
              # Disable start limit.
              # https://unix.stackexchange.com/questions/289629/systemd-restart-always-is-not-honored
              StartLimitIntervalSec = 0;
            };
            Install = {
              WantedBy = [ "default.target" ];
              DefaultInstance = "default";
            };
            Service = {
              Restart = "always";
              RestartSteps = 20;
              RestartMaxDelaySec = 3600;
              ExecStart = "${pkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate run";
              Environment = [
                # INF Cannot determine default origin certificate path. No file cert.pem in [~/.cloudflared ~/.cloudflare-warp ~/cloudflare-warp /etc/cloudflared /usr/local/etc/cloudflared] originCertPath=
                # Obtain the certificate by running `cloudflared login`
                # "TUNNEL_ORIGIN_CERT=%h/.cloudflared/cert.pem"
                # Obtain the tunenl token by running `cloudflared tunnel token $TUNNEL_NAME`
                # "TUNNEL_TOKEN="
              ];
              EnvironmentFile = [
                "-%h/.config/cloudflared/env"
                "-%h/.config/cloudflared/%i.env"
              ];
            };
          };
        }
      )
    ];

  home = {
    extraOutputsToInstall = cfg.extraOutputsToInstall;
    packages = allPackages ++ (lib.optionals cfg.enableHomeManagerTailScale [ pkgs.tailscale ]);
    stateVersion = lib.mkDefault cfg.homeManagerStateVersion;

    activation.linkSystemd =
      let
        inherit (lib) hm;
      in
      hm.dag.entryBefore [ "reloadSystemd" ] ''
        # https://github.com/nix-community/home-manager/issues/4922
        # No need to link systemd units on nixos.
        if [[ -d /etc/nixos ]]; then
          exit 0
        fi
        find $HOME/.config/systemd/user/ \
          -type l \
          -exec bash -c "readlink {} | grep -q $HOME/.nix-profile/share/systemd/user/" \; \
          -delete

        find $HOME/.nix-profile/share/systemd/user/ \
          -type f -o -type l \
          -exec ln -s {} $HOME/.config/systemd/user/ \;
      '';
  };

  home.pointerCursor = {
    enable = true;
    name = "Adwaita";
    package = pkgs.adwaita-icon-theme;
    size = 24;
    x11 = {
      enable = true;
      defaultCursor = "Adwaita";
    };
  };

  gtk = {
    cursorTheme = {
      package = pkgs.bibata-cursors;
      name = "Bibata-Modern-Amber";
      size = 32;
    };
  };
  xdg = {
    portal = {
      enable = cfg.enableHomeManagerXdgPortal;
      config.common.default = "*";
      configPackages = [ pkgs.xdg-desktop-portal-wlr ];
      extraPortals = [ pkgs.xdg-desktop-portal-wlr ];
    };
    mimeApps = {
      enable = true;
      defaultApplicationPackages = with pkgs; [
        firefox-devedition
        zathura
        imv
      ];
      associations = {
        added = {
          "application/pdf" = "firefox-devedition.desktop";
        };
      };
    };
  };
  };
}
