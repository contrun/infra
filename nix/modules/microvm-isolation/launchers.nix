{
  config,
  lib,
  pkgs,
  prefs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  sshKeyDir = cfg.sshKeyDir;
  sshPrivKey = "${sshKeyDir}/id_ed25519";

  enabledVmNames = builtins.filter (name: cfg.vms.${name}.enable) (builtins.attrNames cfg.vms);

  sshOpts = ''-o IdentitiesOnly=yes -i "${sshPrivKey}" -o ForwardAgent=no -o ForwardX11=no -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$HOME/.local/state/microvm-known-hosts" -o ConnectTimeout=5 -o ServerAliveInterval=30'';

  mkEnsureVmSnippet = vmName: ip: ''
    mkdir -p "$HOME/.local/state"
    if [ ! -r "${sshPrivKey}" ]; then
      systemctl start microvm-ssh-keys.service
    fi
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
      if [ "$#" -eq 0 ]; then
        set -- firefox-devedition
      fi
      # Use direct AF_VSOCK with --compress none instead of `waypipe -c lz4 ssh`:
      # eliminates OpenSSH encryption, TCP/TAP framing, and pointless LZ4 CPU burn
      # on incompressible video frames (~2x higher FPS, drastically lower fan/CPU load).
      # --secctx attaches a Wayland security-context-v1 sandbox (supported by Sway 1.12+).
      port=$(shuf -i 20000-60000 -n 1)
      waypipe --vsock -s "$port" --compress none --secctx microvm-browser --title-prefix "[browser] " client &
      wp_pid=$!
      cleanup() {
        kill "$wp_pid" 2>/dev/null || true
        wait "$wp_pid" 2>/dev/null || true
      }
      trap cleanup EXIT INT TERM
      sleep 0.2
      remote_cmd=$(printf '%q ' "$@")
      ssh ${sshOpts} user@${cfg.vms.browser.ip} "exec waypipe --vsock -s 2:$port --compress none server -- $remote_cmd"
    '';
  };

  # Desktop entry derived from firefox-devedition's .desktop file so launchers
  # (rofi, desktop menus, xdg-open) can launch vm-browser directly.
  vmBrowserDesktop =
    pkgs.runCommand "vm-browser-desktop"
      {
        nativeBuildInputs = [ pkgs.desktop-file-utils ];
      }
      ''
        install -d "$out/share/applications"
        sed \
          -e 's|^Name=Firefox Developer Edition$|Name=VM Browser (Firefox Developer Edition)|' \
          -e 's|^Exec=firefox-devedition|Exec=${lib.getExe vmBrowser} firefox-devedition|' \
          -e 's|^\(Actions\|Categories\|MimeType\)=\(.*[^;]\)$|\1=\2;|' \
          -e '/^StartupWMClass=/a Keywords=vm-browser;microvm;browser;firefox;isolated;sandbox;' \
          "${pkgs.firefox-devedition}/share/applications/firefox-devedition.desktop" \
          > "$out/share/applications/vm-browser.desktop"
        desktop-file-validate "$out/share/applications/vm-browser.desktop"
      '';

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
      port=$(shuf -i 20000-60000 -n 1)
      waypipe --vsock -s "$port" --compress none --secctx microvm-aidev --title-prefix "[aidev] " client &
      wp_pid=$!
      cleanup() {
        kill "$wp_pid" 2>/dev/null || true
        wait "$wp_pid" 2>/dev/null || true
      }
      trap cleanup EXIT INT TERM
      sleep 0.2
      remote_cmd=$(printf '%q ' "$@")
      ssh ${sshOpts} dev@${cfg.vms.aidev.ip} "exec waypipe --vsock -s 2:$port --compress none server -- $remote_cmd"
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
        if [ ! -r "${sshPrivKey}" ]; then
          systemctl start microvm-ssh-keys.service
        fi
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
    # Generate an ephemeral per-boot Ed25519 keypair in tmpfs (/run/microvm-ssh) so
    # the host can seamlessly log into every MicroVM without relying on personal/TPM keys.
    # Only `<sshKeyDir>/pub` (public key only) is mounted read-only into guests; the private
    # key stays strictly on the host with mode 0400 owned by the host user.
    systemd.services =
      builtins.listToAttrs (
        map (name: {
          name = "microvm-virtiofsd@${name}";
          value = {
            wants = [ "microvm-ssh-keys.service" ];
            after = [ "microvm-ssh-keys.service" ];
          };
        }) enabledVmNames
      )
      // {
        microvm-ssh-keys = {
          description = "Generate ephemeral per-boot SSH keypair for host-to-MicroVM access";
          wantedBy = [ "multi-user.target" ];
          before = [
            "microvms.target"
          ]
          ++ map (name: "microvm@${name}.service") enabledVmNames
          ++ map (name: "microvm-virtiofsd@${name}.service") enabledVmNames;
          path = [
            pkgs.coreutils
            pkgs.openssh
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            UMask = "0077";
          };
          script = ''
            set -euo pipefail
            KEY_DIR="${sshKeyDir}"
            PUB_DIR="$KEY_DIR/pub"

            # Enforce strict root ownership and 0755 permissions on pub dir so guest sshd
            # StrictModes accepts /run/microvm-ssh-pub/authorized_keys even if tmpfiles
            # pre-created the directory with group-writable permissions.
            install -d -m 0755 -o root -g root "$KEY_DIR" "$PUB_DIR"
            chown root:root "$KEY_DIR" "$PUB_DIR"
            chmod 0755 "$KEY_DIR" "$PUB_DIR"

            if [ ! -s "$KEY_DIR/id_ed25519" ]; then
              rm -f "$KEY_DIR/id_ed25519" "$KEY_DIR/id_ed25519.pub"
              ssh-keygen -q -t ed25519 -N "" -C "microvm-host-ephemeral" -f "$KEY_DIR/id_ed25519"
            fi

            chown "${prefs.owner}:${prefs.ownerGroup}" "$KEY_DIR/id_ed25519"
            chmod 0400 "$KEY_DIR/id_ed25519"

            install -m 0444 -o root -g root "$KEY_DIR/id_ed25519.pub" "$PUB_DIR/authorized_keys"
          '';
        };
      };

    # Configure host SSH client so direct `ssh dev@aidev.vm`, `ssh user@browser.vm`,
    # or VS Code Remote-SSH automatically uses the ephemeral key with ForwardAgent disabled.
    environment.etc."ssh/ssh_config.d/90-microvm-isolation.conf".text = ''
      Host netproxy.vm fileshare.vm browser.vm aidev.vm ${cfg.vms.netproxy.ip} ${cfg.vms.fileshare.ip} ${cfg.vms.browser.ip} ${cfg.vms.aidev.ip}
        IdentityFile ${sshPrivKey}
        IdentitiesOnly yes
        ForwardAgent no
        ForwardX11 no
        StrictHostKeyChecking accept-new
        UserKnownHostsFile ~/.local/state/microvm-known-hosts
    '';

    # Dedicated host-side directories shared into specific MicroVMs (least privilege).
    systemd.tmpfiles.rules =
      lib.optional cfg.vms.browser.enable "d ${prefs.home}/Downloads/browser-vm 0750 ${prefs.owner} ${prefs.ownerGroup} -"
      ++ lib.optional cfg.vms.aidev.enable "d ${prefs.home}/Workspace/sandbox 0750 ${prefs.owner} ${prefs.ownerGroup} -"
      ++ lib.optional cfg.vms.fileshare.enable "d /var/lib/microvms/fileshare/shared 0770 ${prefs.owner} ${prefs.ownerGroup} -";

    # Allow members of @wheel to start/stop/restart MicroVMs, keygen, and wg-proxy-host without interactive sudo prompts.
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            (/^(microvm@[a-z0-9_-]+|microvm-ssh-keys|wg-proxy-host)\.service$/.test(action.lookup("unit"))) &&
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
      ++ lib.optionals cfg.vms.browser.enable [
        vmBrowser
        vmBrowserDesktop
      ]
      ++ lib.optionals cfg.vms.aidev.enable [
        vmAidev
        vmAidevGui
      ]
      ++ lib.optional cfg.vms.fileshare.enable (vmCtl "fileshare")
      ++ lib.optional cfg.vms.netproxy.enable (vmCtl "netproxy");
  };
}
