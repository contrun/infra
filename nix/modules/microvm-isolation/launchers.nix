{
  config,
  lib,
  pkgs,
  prefs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;

  sshArgsStr = lib.concatStringsSep " " [
    "-o"
    "ForwardAgent=no"
    "-o"
    "ForwardX11=no"
    "-o"
    "StrictHostKeyChecking=accept-new"
    "-o"
    "UserKnownHostsFile=\"$HOME/.local/state/microvm-known-hosts\""
    "-o"
    "ConnectTimeout=5"
    "-o"
    "ServerAliveInterval=30"
  ];

  mkEnsureVmSnippet = vmName: ip: ''
    mkdir -p "$HOME/.local/state"
    if ! systemctl is-active --quiet "microvm@${vmName}.service"; then
      echo "Starting microvm@${vmName}..." >&2
      systemctl start "microvm@${vmName}.service"
    fi
    for _ in $(seq 1 60); do
      if ${lib.getExe' pkgs.netcat "nc"} -z -w 1 ${ip} 22 2>/dev/null; then
        break
      fi
      sleep 0.25
    done
  '';

  vmBrowser = pkgs.writeShellApplication {
    name = "vm-browser";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      waypipe
      netcat
      coreutils
    ];
    text = ''
      ${mkEnsureVmSnippet "browser" cfg.vms.browser.ip}
      cmd="''${*:-firefox-devedition}"
      exec waypipe --compress lz4 ssh ${sshArgsStr} user@${cfg.vms.browser.ip} -- "$cmd"
    '';
  };

  vmAidev = pkgs.writeShellApplication {
    name = "vm-aidev";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      netcat
      coreutils
    ];
    text = ''
      ${mkEnsureVmSnippet "aidev" cfg.vms.aidev.ip}
      if [ "$#" -eq 0 ]; then
        exec ssh -t ${sshArgsStr} dev@${cfg.vms.aidev.ip} "cd /workspace && exec \$SHELL -l"
      else
        exec ssh -t ${sshArgsStr} dev@${cfg.vms.aidev.ip} -- "$@"
      fi
    '';
  };

  vmAidevGui = pkgs.writeShellApplication {
    name = "vm-aidev-gui";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      waypipe
      netcat
      coreutils
    ];
    text = ''
      if [ "$#" -eq 0 ]; then
        echo "Usage: vm-aidev-gui <command> [args...]" >&2
        exit 1
      fi
      ${mkEnsureVmSnippet "aidev" cfg.vms.aidev.ip}
      exec waypipe --compress lz4 ssh ${sshArgsStr} dev@${cfg.vms.aidev.ip} -- "$@"
    '';
  };

  vmCtl =
    vmName:
    pkgs.writeShellApplication {
      name = "vm-${vmName}";
      runtimeInputs = with pkgs; [ systemd ];
      text = ''
        action="''${1:-status}"
        case "$action" in
          start|stop|restart|status)
            exec systemctl "$action" "microvm@${vmName}.service"
            ;;
          logs)
            exec journalctl -u "microvm@${vmName}.service" -n 100 -f
            ;;
          *)
            echo "Usage: vm-${vmName} {start|stop|restart|status|logs}" >&2
            exit 1
            ;;
        esac
      '';
    };

  vmStatus = pkgs.writeShellApplication {
    name = "vm-status";
    runtimeInputs = with pkgs; [ systemd ];
    text = ''
      for vm in netproxy fileshare browser aidev; do
        state=$(systemctl is-active "microvm@$vm.service" 2>/dev/null || true)
        printf "%-12s %s\n" "$vm" "$state"
      done
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    # Dedicated host-side directories shared into specific MicroVMs (least privilege).
    systemd.tmpfiles.rules =
      lib.optional cfg.vms.browser.enable "d ${prefs.home}/Downloads/browser-vm 0750 ${prefs.owner} ${prefs.ownerGroup} -"
      ++ lib.optional cfg.vms.aidev.enable "d ${prefs.home}/Workspace/sandbox 0750 ${prefs.owner} ${prefs.ownerGroup} -"
      ++ lib.optional cfg.vms.fileshare.enable "d /var/lib/microvms/fileshare/shared 0770 ${prefs.owner} ${prefs.ownerGroup} -";

    # Allow members of @wheel to start/stop/restart MicroVMs without interactive sudo prompts
    # when launching `vm-browser` or `vm-aidev`.
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            /^microvm@[a-z0-9_-]+\.service$/.test(action.lookup("unit")) &&
            subject.isInGroup("wheel")) {
          return polkit.Result.YES;
        }
      });
    '';

    environment.systemPackages =
      [
        pkgs.waypipe
        vmStatus
      ]
      ++ lib.optional cfg.vms.browser.enable vmBrowser
      ++ lib.optionals cfg.vms.aidev.enable [
        vmAidev
        vmAidevGui
      ]
      ++ lib.optional cfg.vms.fileshare.enable (vmCtl "fileshare")
      ++ lib.optional cfg.vms.netproxy.enable (vmCtl "netproxy");
  };
}
