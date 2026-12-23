{
  config,
  lib,
  pkgs,
  prefs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;

  sshOpts = ''-o ForwardAgent=no -o ForwardX11=no -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$HOME/.local/state/microvm-known-hosts" -o ConnectTimeout=5 -o ServerAliveInterval=30'';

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
      exec waypipe --compress lz4 ssh ${sshOpts} user@${cfg.vms.browser.ip} -- "$cmd"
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
        exec ssh -t ${sshOpts} dev@${cfg.vms.aidev.ip} "cd /workspace && exec \$SHELL -l"
      else
        exec ssh -t ${sshOpts} dev@${cfg.vms.aidev.ip} -- "$@"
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
      exec waypipe --compress lz4 ssh ${sshOpts} dev@${cfg.vms.aidev.ip} -- "$@"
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

  # Dynamic runtime controller for WireGuard-based per-VM proxy routing and netproxy's TUN proxy.
  vmProxy = pkgs.writeShellApplication {
    name = "vm-proxy";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      coreutils
    ];
    text = ''
      usage() {
        cat >&2 <<'EOF'
      Usage:
        vm-proxy status                     Show wg-proxy state per VM & netproxy TUN state
        vm-proxy on  <browser|aidev|fileshare|host>   Route target through netproxy via WireGuard
        vm-proxy off <browser|aidev|fileshare|host>   Bypass netproxy (direct NAT) for target
        vm-proxy tun <on|off|status>        Enable/disable sing-box TUN capture inside netproxy
      EOF
        exit 1
      }

      vm_ip() {
        case "$1" in
          netproxy)  echo "${cfg.vms.netproxy.ip}" ;;
          fileshare) echo "${cfg.vms.fileshare.ip}" ;;
          browser)   echo "${cfg.vms.browser.ip}" ;;
          aidev)     echo "${cfg.vms.aidev.ip}" ;;
          *)         return 1 ;;
        esac
      }

      ssh_vm() {
        local ip="$1"
        shift
        mkdir -p "$HOME/.local/state"
        ssh ${sshOpts} "root@$ip" -- "$@"
      }

      cmd="''${1:-status}"
      case "$cmd" in
        status)
          net_state=$(systemctl is-active microvm@netproxy.service 2>/dev/null || true)
          if [ "$net_state" = "active" ]; then
            tun_state=$(ssh_vm "${cfg.vms.netproxy.ip}" "systemctl is-active sing-box.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
            wg_srv=$(ssh_vm "${cfg.vms.netproxy.ip}" "systemctl is-active wg-proxy.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
          else
            tun_state="vm-stopped"
            wg_srv="vm-stopped"
          fi
          printf "%-12s vm=%-10s wg-server=%-12s sing-box-tun=%s\n" "netproxy" "$net_state" "$wg_srv" "$tun_state"

          host_wg=$(systemctl is-active wg-proxy-host.service 2>/dev/null || true)
          printf "%-12s vm=%-10s wg-proxy=%s\n" "host" "bare-metal" "$host_wg"

          for vm in fileshare browser aidev; do
            st=$(systemctl is-active "microvm@$vm.service" 2>/dev/null || true)
            if [ "$st" = "active" ]; then
              ip=$(vm_ip "$vm")
              wg_st=$(ssh_vm "$ip" "systemctl is-active wg-proxy.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
            else
              wg_st="vm-stopped"
            fi
            printf "%-12s vm=%-10s wg-proxy=%s\n" "$vm" "$st" "$wg_st"
          done
          ;;

        on|off)
          target="''${2:-}"
          [ -n "$target" ] || usage
          action="start"
          [ "$cmd" = "off" ] && action="stop"

          if [ "$target" = "host" ]; then
            exec systemctl "$action" wg-proxy-host.service
          fi

          ip=$(vm_ip "$target") || usage
          if ! systemctl is-active --quiet "microvm@$target.service"; then
            echo "microvm@$target.service is not running." >&2
            exit 1
          fi
          if [ "$cmd" = "on" ] && ! systemctl is-active --quiet microvm@netproxy.service; then
            echo "Starting microvm@netproxy.service first..." >&2
            systemctl start microvm@netproxy.service
          fi
          ssh_vm "$ip" "systemctl $action wg-proxy.service"
          echo "$target: wg-proxy $cmd"
          ;;

        tun)
          sub="''${2:-status}"
          if ! systemctl is-active --quiet microvm@netproxy.service; then
            echo "microvm@netproxy.service is not running." >&2
            exit 1
          fi
          case "$sub" in
            on)
              ssh_vm "${cfg.vms.netproxy.ip}" "systemctl start sing-box.service"
              echo "netproxy: sing-box TUN enabled"
              ;;
            off)
              ssh_vm "${cfg.vms.netproxy.ip}" "systemctl stop sing-box.service"
              echo "netproxy: sing-box TUN disabled (direct NAT forwarding)"
              ;;
            status)
              ssh_vm "${cfg.vms.netproxy.ip}" "systemctl status sing-box.service --no-pager"
              ;;
            *) usage ;;
          esac
          ;;

        *)
          usage
          ;;
      esac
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

    # Allow members of @wheel to start/stop/restart MicroVMs and wg-proxy-host without interactive sudo prompts.
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            (/^(microvm@[a-z0-9_-]+|wg-proxy-host)\.service$/.test(action.lookup("unit"))) &&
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
      ++ lib.optional (cfg.wgProxy.enable && cfg.vms.netproxy.enable) vmProxy
      ++ lib.optional cfg.vms.browser.enable vmBrowser
      ++ lib.optionals cfg.vms.aidev.enable [
        vmAidev
        vmAidevGui
      ]
      ++ lib.optional cfg.vms.fileshare.enable (vmCtl "fileshare")
      ++ lib.optional cfg.vms.netproxy.enable (vmCtl "netproxy");
  };
}
