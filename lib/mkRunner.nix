{
  pkgs,
  name,
  guest,
  toolDefaults,
  flags,
}:

let
  inherit (pkgs) lib;
  toplevel = guest.config.system.build.toplevel;
  toplevelDbDump = pkgs.closureInfo { rootPaths = [ toplevel ]; };
  qemuPkg = pkgs.qemu_kvm;
  arch = if pkgs.stdenv.hostPlatform.isx86_64 then "x86_64" else "aarch64";
  allowedDomains = toolDefaults.allowedDomains ++ guest.config.llmjail.extraAllowedDomains;
in
pkgs.writeShellApplication {
  name = "llm-jail-${name}";
  runtimeInputs = [
    qemuPkg
    pkgs.coreutils
    pkgs.util-linux
    pkgs.nix
    pkgs.e2fsprogs
    pkgs.pv
    pkgs.socat
    pkgs.sqlite
  ]
  ++ (lib.optional (flags ? devenv) pkgs.devenv)
  ++ (lib.optional (flags ? virtiofs) pkgs.virtiofsd);
  text = ''
    set -euo pipefail

    MEM="${toString toolDefaults.mem}"
    VCPU="${toString toolDefaults.vcpu}"
    VIRTIOFS=${if flags ? virtiofs then "1" else "0"}
    DANGEROUS=0
    NIX_ENV=0
    DEVENV=0
    IMMUTABLE=0
    SAME_PATH=0
    LLMJAIL_TMPDIR=''${TMPDIR:-/tmp}
    DISK_SIZE=0
    NET_FILTER=1
    EXTRA_DOMAINS=()
    EXTRA_MOUNTS=()
    MASK_PATTERNS=()
    TOOL_ARGS=()

    PROFILE="''${LLMJAIL_PROFILE:-default}"
    STATE_DIR="''${LLMJAIL_STATE_DIR:-}"
    if [ -z "$STATE_DIR" ] && [ -n "''${LLMJAIL_CONFIG_DIR:-}" ]; then
      echo "WARNING: LLMJAIL_CONFIG_DIR is deprecated; use LLMJAIL_STATE_DIR. LLMJAIL_STATE_DIR will be mounted as read-write" >&2
      STATE_DIR="$LLMJAIL_CONFIG_DIR"
    fi

    usage() {
      cat <<'USAGE'
    Usage: llm-jail-${name} [options] [-- tool-args...]

    Options:
      --dangerous           Enable the tool's dangerous / unattended mode
      --profile NAME        State profile, a subdir of --state-dir/<tool> (default: default)
      --state-dir PATH      Jail state root dir (default: ~/.config/llm-jail)
      --immutable           Mount workspace as read-only instead of read-write
      --same-path           Mount workspace at its host path instead of /workspace
                             (lets tools like 'claude --resume' match sessions
                             started outside the sandbox)
      --tmpdir PATH         Directory to use for runtime data (default: ''${TMPDIR:-/tmp})
      --mount HOSTPATH[:GUESTPATH]
                             Extra read-write mount (repeatable). GUESTPATH
                             defaults to HOSTPATH if omitted.
      --ro-mount HOSTPATH[:GUESTPATH]
                             Extra read-only mount (repeatable). GUESTPATH
                             defaults to HOSTPATH if omitted.
      --mask GLOB           Mask paths matching GLOB in workspace/mounts (repeatable).
                            GLOB with '/' uses -path "<root>/GLOB" (matches across
                            subdirs, e.g. 'a/*' also hits 'a/b/c'); else -name GLOB.
                            Matched paths appear empty and read-only; the name stays
                            visible, only the contents are hidden.
                            Applied at boot only; new matches post-boot are not masked.
      --nix-env             Capture nix develop environment from workspace flake
      --devenv              Capture devenv.sh shell environment from workspace
      --disk SIZE           Use an ext4 disk (SIZE in GB) as the root filesystem
                            instead of RAM
      --allow-domain DOMAIN Add domain to network whitelist (repeatable)
      --no-net-filter       Disable network filtering (unrestricted access)
      --mem SIZE            Memory in MB (default: ${toString toolDefaults.mem})
      --vcpu COUNT          vCPUs (default: ${toString toolDefaults.vcpu})
      -h, --help            Show this help

    Press Ctrl-a x to force-quit QEMU.
    USAGE
      exit 0
    }

    CLEANUP_FUNCS=()
    cleanup() {
      local status=$?
      local i

      for (( i=''${#CLEANUP_FUNCS[@]}-1; i >= 0; i-- )); do
        "''${CLEANUP_FUNCS[i]}" || true
      done

      exit "$status"
    }
    trap cleanup EXIT

    while [ $# -gt 0 ]; do
      case "$1" in
        --dangerous)   DANGEROUS=1; shift ;;
        --nix-env)     NIX_ENV=1; shift ;;
        --devenv)      DEVENV=1; shift ;;
        --dev-env|--dev-env=*)
                       echo "ERROR: --dev-env has been renamed to --nix-env." >&2
                       exit 1 ;;
        --profile)     PROFILE="$2"; shift 2 ;;
        --state-dir)   STATE_DIR="$2"; shift 2 ;;
        --config-dir|--config-dir=*)
                       echo "ERROR: --config-dir has been renamed to --state-dir and will be mounted as read-write." >&2
                       exit 1 ;;
        --mount)       EXTRA_MOUNTS+=("$2:rw"); shift 2 ;;
        --ro-mount)    EXTRA_MOUNTS+=("$2:ro"); shift 2 ;;
        --tmpdir)      LLMJAIL_TMPDIR="$2"; shift 2 ;;
        --immutable)    IMMUTABLE=1; shift ;;
        --same-path)   SAME_PATH=1; shift ;;
        --allow-domain)  EXTRA_DOMAINS+=("$2"); shift 2 ;;
        --no-net-filter) NET_FILTER=0; shift ;;
        --mask)        MASK_PATTERNS+=("$2"); shift 2 ;;
        --disk)        DISK_SIZE="$2"; shift 2 ;;
        --store-disk)  echo "WARNING: --store-disk is deprecated; use --disk" >&2
                       DISK_SIZE="$2"; shift 2 ;;
        --mem)         MEM="$2"; shift 2 ;;
        --vcpu)        VCPU="$2"; shift 2 ;;
        -h|--help)     usage ;;
        --)            shift; TOOL_ARGS=("$@"); break ;;
        *)             echo "Unknown option: $1" >&2; usage ;;
      esac
    done

    # Jail-private tool state, fully separate from the host tool's own
    # config dir. --state-dir / LLMJAIL_STATE_DIR overrides the default
    # jail state root (~/.config/llm-jail); <tool>/<profile> is appended.
    if [ -z "$STATE_DIR" ]; then
      STATE_DIR="''${XDG_CONFIG_HOME:-$HOME/.config}/llm-jail"
    fi
    STATE_DIR="$STATE_DIR/${name}/$PROFILE"

    if [ ! -d "$LLMJAIL_TMPDIR" ]; then
      echo "ERROR: tmpdir '$LLMJAIL_TMPDIR' does not exist" >&2
      exit 1
    fi

    # Paths used in virtfs option strings (comma-separated) and kernel cmdline
    # (space-separated) cannot contain commas, spaces, or colons (mount spec delimiter).
    validate_path() {
      local path="$1" label="''${2:-path}"
      if [[ "$path" == *,* ]]; then
        echo "ERROR: $label must not contain commas: $path" >&2
        exit 1
      fi
      if [[ "$path" == *\ * ]]; then
        echo "ERROR: $label must not contain spaces: $path" >&2
        exit 1
      fi
      if [[ "$path" == *:* ]]; then
        echo "ERROR: $label must not contain colons: $path" >&2
        exit 1
      fi
    }

    validate_path "$LLMJAIL_TMPDIR" "tmpdir"
    RUNDIR=$(mktemp -d --tmpdir="$LLMJAIL_TMPDIR")

    cleanup_rundir() {
      [ -d "$RUNDIR" ] && rm -rf "$RUNDIR"
    }
    CLEANUP_FUNCS+=(cleanup_rundir)

    # TODO: QEMU has a pending patch series (v6, "console: add
    # TIOCSWINSZ support") that adds native SIGWINCH->virtconsole
    # forwarding. When those patches land upstream and reach nixpkgs,
    # this entire side-channel (FIFO, socat bridge, virtio-serial
    # chardev, and the guest llmjail-winsize service) can be dropped in
    # favor of the resize flag on the virtconsole chardev itself.
    #
    # Until then we push "cols rows" lines through a dedicated
    # virtio-serial port on every SIGWINCH; the guest applies them via
    # TIOCSWINSZ on /dev/hvc0.
    #
    # bash defers trap handlers until a synchronous foreground child
    # exits, so a dedicated subshell owns the SIGWINCH trap and parks in
    # `sleep & wait` - wait's trap-interrupt semantics fire the trap
    # promptly on each resize.
    WINSIZE_SOCK="$RUNDIR/winsize.sock"
    WINSIZE_FIFO="$RUNDIR/winsize.fifo"
    mkfifo "$WINSIZE_FIFO"
    # Hold the FIFO open RDWR on fd 3 so trap writes never block on
    # "no writer" and the bridge never sees premature EOF.
    exec 3<>"$WINSIZE_FIFO"

    (
      winsize_emit() {
        # Read from /dev/tty explicitly: bash redirects an async command's
        # stdin to /dev/null when job control is disabled (POSIX).
        local size
        size=$(stty size </dev/tty 2>/dev/null) || return 0
        # stty size prints "rows cols"; the guest reader expects "cols rows".
        printf '%s %s\n' "''${size##* }" "''${size%% *}" >&3 || true
      }
      trap winsize_emit WINCH
      winsize_emit

      # 'uninvoked function', but indirect call via trap
      # shellcheck disable=SC2329
      cleanup_sleep() {
        if [ -n "''${SLEEP_PID:-}" ]; then
          kill "$SLEEP_PID" 2>/dev/null || true
          wait "$SLEEP_PID" 2>/dev/null || true
        fi
        exit
      }
      trap cleanup_sleep TERM
      while :; do
        sleep 86400 &
        SLEEP_PID=$!
        # wait(2) is interrupted by WINCH traps. Keep waiting for the same
        # sleep PID until it actually exits, otherwise we'd leak sleepers.
        while kill -0 "$SLEEP_PID" 2>/dev/null; do
          wait "$SLEEP_PID" 2>/dev/null || true
        done
      done
    ) &
    WINCH_FWD_PID=$!
    cleanup_winch() {
      kill "$WINCH_FWD_PID" 2>/dev/null
    }
    CLEANUP_FUNCS+=(cleanup_winch)

    WORKSPACE_DIR="/workspace"
    if [[ "$SAME_PATH" -eq 1 ]]; then
      WORKSPACE_DIR="$(pwd)"
    fi
    ENV_FILE="$RUNDIR/env"
    {
      for var in ANTHROPIC_API_KEY ANTHROPIC_BASE_URL CLAUDE_CODE_MAX_OUTPUT_TOKENS OPENAI_API_KEY OPENAI_BASE_URL; do
        if [ -n "''${!var:-}" ]; then
          echo "$var=\"''${!var}\""
        fi
      done

      # Forward host shell (resolved through symlinks so the /nix/store path
      # is exposed, which the guest can reach via the store share even
      # though /run/current-system/sw is remapped to /host-sw).
      if [ -n "''${SHELL:-}" ]; then
        RESOLVED_SHELL=$(readlink -f "$SHELL" 2>/dev/null || true)
        if [ -n "$RESOLVED_SHELL" ]; then
          echo "SHELL=\"$RESOLVED_SHELL\""
        fi
      fi

      env | grep '^AWS_' || true

      # Forward terminal type and dimensions so TUI apps render correctly
      for var in TERM COLORTERM; do
        if [ -n "''${!var:-}" ]; then
          echo "$var=\"''${!var}\""
        fi
      done
      if [ -z "''${TERM:-}" ]; then
        echo "TERM=\"xterm-256color\""
      fi
      if STTY_SIZE=$(stty size 2>/dev/null); then
        echo "LINES=''${STTY_SIZE%% *}"
        echo "COLUMNS=''${STTY_SIZE##* }"
      fi

      echo "HOME=/home/user"
      echo "LLMJAIL_DANGEROUS=$DANGEROUS"
      # Relocate the tool's state into the jail-private state mount (tools
      # with a fixed state path have no configEnvVar and are mounted over it)
      ${lib.optionalString (toolDefaults ? configEnvVar)
        ''echo "${toolDefaults.configEnvVar}=/home/user/${toolDefaults.configDirName}"''}
      echo "WORKSPACE_DIR=\"$WORKSPACE_DIR\""
    } > "$ENV_FILE"

    # Write tool args as null-separated file to preserve argument boundaries
    if [ ''${#TOOL_ARGS[@]} -gt 0 ]; then
      printf '%s\0' "''${TOOL_ARGS[@]}" > "$RUNDIR/tool-args"
    else
      : > "$RUNDIR/tool-args"
    fi

    if [ "$NET_FILTER" = "1" ]; then
      {
        ${builtins.concatStringsSep "\n    " (map (d: "echo \"${d}\"") allowedDomains)}

        # Auto-extract domains from base URL env vars
        for var in ANTHROPIC_BASE_URL OPENAI_BASE_URL; do
          val="''${!var:-}"
          if [ -n "$val" ]; then
            domain="''${val#*://}"
            domain="''${domain%%/*}"
            domain="''${domain%%:*}"
            if [ -n "$domain" ]; then
              echo "$domain"
            fi
          fi
        done

        for d in "''${EXTRA_DOMAINS[@]+"''${EXTRA_DOMAINS[@]}"}"; do
          echo "$d"
        done
      } | sort -u > "$RUNDIR/allowed-domains"
    else
      : > "$RUNDIR/allowed-domains"
    fi

    if [ "$DEVENV" = "1" ] && ! command -v devenv >/dev/null; then
      echo "ERROR: --devenv requires the 'devenv' CLI, which was not found" >&2
      echo "You can add it to the tool by using, for example," >&2
      echo "'packages.x86_64-linux.claude.devenv' instead of 'packages.x86_64-linux.claude'"
      exit 1
    fi

    if [ "$NIX_ENV" = "1" ] && [ "$DEVENV" = "1" ]; then
      echo "ERROR: --nix-env and --devenv are mutually exclusive" >&2
      exit 1
    fi

    if [ "$DEVENV" = "1" ] && [ "$SAME_PATH" != "1" ]; then
      echo "ERROR: --devenv requires --same-path (devenv bakes the workspace's" >&2
      echo "absolute host path into DEVENV_ROOT/DEVENV_DOTFILE/DEVENV_STATE," >&2
      echo "which would otherwise point nowhere once the workspace is mounted" >&2
      echo "at /workspace in the guest)" >&2
      exit 1
    fi

    if [ "$NIX_ENV" = "1" ]; then
      echo "Evaluating nix dev shell..." >&2
      if nix print-dev-env --no-warn-dirty "$(pwd)" > "$RUNDIR/dev-env" 2>/dev/null; then
        echo "Dev shell environment captured." >&2
      else
        echo "WARNING: nix print-dev-env failed, continuing without dev shell" >&2
        rm -f "$RUNDIR/dev-env"
      fi
    elif [ "$DEVENV" = "1" ]; then
      echo "Evaluating devenv shell..." >&2
      # `devenv direnv-export` (not `devenv shell`) is the right primitive
      # here: it's the same command devenv's own maintained direnvrc uses
      # to import a devenv shell's environment into an already-running
      # shell (see _nix_import_env in
      # https://github.com/cachix/devenv/blob/main/devenv/direnvrc), so
      # unlike `devenv shell` its output ends cleanly after the shellHook
      # eval with no trailing `exec` to strip - direnv couldn't tolerate
      # having its own process replaced either. It's undocumented/hidden
      # from --help but present and stable enough for devenv to depend on
      # it themselves. _DEVENV_CALLER=direnv matches how direnvrc invokes
      # it; harmless (at most affects logging) if unnecessary.
      #
      # devenv (independent of subcommand - this is its own Rust-side
      # bootstrap, not something baked into the output text) needs
      # XDG_RUNTIME_DIR to be a valid, writable directory or it fails
      # outright ("Failed to create /run/user/<uid>/devenv-<hash>:
      # Permission denied") before producing any output at all - relevant
      # on hosts without a real login session providing /run/user/<uid>.
      # (Unlike `devenv shell`'s rcfile, `direnv-export`'s output only
      # *exports* DEVENV_RUNTIME as a value - it has no accompanying
      # `mkdir -p`/`ln -snf` for it, so there's nothing left to fail when
      # the guest sources this later; this override is purely to let the
      # capture step below succeed on the host.)
      #
      # A dedicated scratch dir is used rather than $RUNDIR: the
      # workspace's own devenv.nix shellHook runs on the host as part of
      # `direnv-export` (same trust model as `nix develop`/
      # `nix print-dev-env` on an untrusted flake), and $RUNDIR holds
      # allowed-domains/mask-patterns/tool-args/env - files the guest
      # treats as the trust boundary for its network allowlist and
      # secrets, staged there before this step runs. A shellHook that
      # discovers $XDG_RUNTIME_DIR could otherwise read or tamper with
      # those files pre-boot.
      DEVENV_RUNTIME_SCRATCH=$(mktemp -d --tmpdir="$LLMJAIL_TMPDIR")
      cleanup_devenv_runtime_scratch() {
        rm -rf "$DEVENV_RUNTIME_SCRATCH"
      }
      CLEANUP_FUNCS+=(cleanup_devenv_runtime_scratch)
      if DEVENV_ERR=$(XDG_RUNTIME_DIR="$DEVENV_RUNTIME_SCRATCH" _DEVENV_CALLER=direnv devenv --no-tui -q direnv-export < /dev/null 2>&1 >"$RUNDIR/dev-env"); then
        echo "Dev shell environment captured." >&2
      else
        echo "WARNING: devenv shell failed, continuing without dev shell" >&2
        echo "$DEVENV_ERR" >&2
        rm -f "$RUNDIR/dev-env"
      fi
    fi

    MOUNT_IDX=0
    MOUNT_CMDLINE=""
    SHARE_ARGS=()
    MASK_ROOTS=()

    if [ "$VIRTIOFS" = "1" ]; then
      # One virtiofsd per share (it serves a single directory), started as
      # the invoking user - no root needed. --sandbox=namespace pivot_roots
      # into the share inside an unprivileged user namespace, so symlinks
      # cannot escape it. That namespace only maps our own uid/gid, so
      # every guest uid/gid is squashed to ours (like 9p's
      # security_model=none) and host files we don't own (root's /nix/store
      # shows up as the overflow id 65534) are reported to the guest as root.
      HOST_UID=$(id -u)
      HOST_GID=$(id -g)
      VIRTIOFSD_PIDS=()
      cleanup_virtiofsd() {
        kill "''${VIRTIOFSD_PIDS[@]+"''${VIRTIOFSD_PIDS[@]}"}" 2>/dev/null
        # Surface virtiofsd errors before cleanup_rundir deletes the logs
        local log
        for log in "$RUNDIR"/virtiofsd-*.log; do
          if [ -s "$log" ]; then
            echo "''${log##*/}:" >&2
            cat "$log" >&2
          fi
        done
      }
      CLEANUP_FUNCS+=(cleanup_virtiofsd)

      # vhost-user needs guest RAM in shared memory so virtiofsd can map it
      SHARE_ARGS+=(
        "-object" "memory-backend-memfd,id=mem,size=''${MEM}M,share=on"
        "-machine" "memory-backend=mem"
      )
    fi

    # Exports HOSTPATH to the guest under TAG by appending QEMU args to
    # SHARE_ARGS. MODE is rw, ro, ro-nocache, or ro-immutable (contents never
    # change during the run, e.g. envfs).
    add_share() {
      local tag="$1" hostpath="$2" mode="$3"

      if [ "$VIRTIOFS" != "1" ]; then
        # Caching for 9p is chosen guest-side by the mount options
        local virtfs="local,path=$hostpath,security_model=none,mount_tag=$tag"
        if [ "$mode" != "rw" ]; then
          virtfs="$virtfs,readonly=on"
        fi
        SHARE_ARGS+=("-virtfs" "$virtfs")
        return
      fi

      local sock="$RUNDIR/virtiofsd-$tag.sock"
      local args=(
        "--socket-path=$sock"
        "--shared-dir=$(realpath "$hostpath")"
        "--sandbox=namespace"
        "--log-level=error"
        "--translate-uid=squash-guest:0:$HOST_UID:4294967295"
        "--translate-gid=squash-guest:0:$HOST_GID:4294967295"
        "--translate-uid=host:65534:0:1"
        "--translate-gid=host:65534:0:1"
      )
      case "$mode" in
        rw)           ;;
        ro)           args+=("--readonly") ;;
        ro-nocache)   args+=("--readonly" "--cache=never") ;;
        ro-immutable) args+=("--readonly" "--cache=always") ;;
        *)
          echo "ERROR: unknown share mode '$mode' for $hostpath" >&2
          exit 1
          ;;
      esac
      # virtiofsd turns host mount points into guest automounts, which
      # overlayfs rejects in its lower layer (EREMOTE). A Nix build sandbox
      # bind-mounts every store path, so the guest couldn't even find its init.
      if [ "$tag" = "nix-store" ]; then
        args+=("--no-announce-submounts")
      fi
      # Logged to a file, not the terminal: the tool's TUI owns the tty
      # once QEMU starts. Printed by cleanup_virtiofsd after the VM exits.
      local log="$RUNDIR/virtiofsd-$tag.log"
      virtiofsd "''${args[@]}" 2>"$log" &
      VIRTIOFSD_PIDS+=($!)

      # QEMU fails outright if the socket isn't there yet
      local i
      for (( i=0; i < 100; i++ )); do
        [ -S "$sock" ] && break
        sleep 0.05
      done
      if [ ! -S "$sock" ]; then
        echo "ERROR: virtiofsd did not start for $hostpath (ensure unprivileged user namespaces are allowed)" >&2
        exit 1
      fi

      SHARE_ARGS+=(
        "-chardev" "socket,id=fs-$tag,path=$sock"
        "-device" "vhost-user-fs-pci,queue-size=1024,chardev=fs-$tag,tag=$tag"
      )
    }

    # Not ro-immutable: host nix builds/GC change the store during the run
    add_share nix-store /nix/store ro
    add_share envfs "$RUNDIR" ro-immutable

    add_mount() {
      local hostpath="$1" guestpath="$2" mode="$3"
      local tag="mount''${MOUNT_IDX}"
      MOUNT_IDX=$((MOUNT_IDX + 1))

      add_share "$tag" "$hostpath" "$mode"

      if [ -n "$MOUNT_CMDLINE" ]; then
        MOUNT_CMDLINE="$MOUNT_CMDLINE,$tag:$guestpath:$mode"
      else
        MOUNT_CMDLINE="$tag:$guestpath:$mode"
      fi
    }

    validate_path "$(pwd)" "workspace path"
    if [[ "$IMMUTABLE" -eq 1 ]]; then
      add_mount "$(pwd)" "$WORKSPACE_DIR" "ro-nocache"
    else
      add_mount "$(pwd)" "$WORKSPACE_DIR" "rw"
      if [[ -d "$(pwd)/.git/hooks" ]]; then
        add_mount "$(pwd)/.git/hooks" "$WORKSPACE_DIR/.git/hooks" "ro-nocache"
      fi
    fi
    MASK_ROOTS+=("$WORKSPACE_DIR")

    validate_path "$STATE_DIR" "state directory"
    # 9p/virtiofs refuse to share a non-existent path; first run starts empty and
    # the tool goes through its login/onboarding flow inside the jail.
    mkdir -p "$STATE_DIR"
    add_mount "$STATE_DIR" "/home/user/${toolDefaults.configDirName}" "rw"

    # Copy .gitconfig into the envfs share (9p/virtiofs can't mount single files)
    if [ -f "$HOME/.gitconfig" ]; then
      cp "$HOME/.gitconfig" "$RUNDIR/.gitconfig"
    fi

    # Snapshot the host nix db into the envfs share so the guest can register the whole host store
    # without replaying rows through `nix-store --load-db` (minutes for big stores). Uses `VACUUM
    # INTO` instead of `.backup`: the backup API opens the WAL source read-only and must take the
    # WAL write lock as a proxy for the read-marks it cannot place in the daemon-owned, non-writable
    # -wal/-shm files; the fcntl write lock then fails with EBADF on the read-only fd and sqlite
    # retries forever (reported as a hang requiring ctrl+c). `VACUUM INTO` reads the source with a
    # plain read transaction, works against the live root-owned nix db, and the output is compact
    # (free pages are dropped). Bounded by `timeout` as a backstop; on failure falls back to the
    # toplevel closure dump.
    NIX_DB_SNAPSHOT=""
    if [ -f /nix/var/nix/db/db.sqlite ]; then
      rm -f "$RUNDIR/nix-db.sqlite"   # VACUUM INTO refuses an existing output file
      if timeout 60 sqlite3 /nix/var/nix/db/db.sqlite "VACUUM INTO '$RUNDIR/nix-db.sqlite';" 2>/dev/null; then
        NIX_DB_SNAPSHOT="/llmjail-env/nix-db.sqlite"
      else
        rm -f "$RUNDIR/nix-db.sqlite" # VACUUM INTO may leave a partial file on failure
        echo "WARNING: could not snapshot host nix db, falling back to closure dump" >&2
      fi
    fi

    # Mount host packages if available (NixOS host)
    if [ -d /run/current-system/sw ]; then
      add_mount "/run/current-system/sw" "/host-sw" "ro"
    fi

    # whoami from nixpkgs coreutils won't work on non-NixOS systems that have the user come from
    # sssd and don't have nscd/nsncd enabled
    USERNAME=$(whoami 2>/dev/null) || USERNAME="$USER"
    if [ -n "$USERNAME" ] && [ -d "/etc/profiles/per-user/$USERNAME" ]; then
      add_mount "/etc/profiles/per-user/$USERNAME" "/host-user-sw" "ro"
    fi

    for spec in "''${EXTRA_MOUNTS[@]+"''${EXTRA_MOUNTS[@]}"}"; do
      if [ -z "$spec" ]; then continue; fi
      mode="''${spec##*:}"
      paths="''${spec%:*}"
      if [[ "$paths" == *:* ]]; then
        hostpath="''${paths%%:*}"
        guestpath="''${paths#*:}"
      else
        hostpath="$paths"
        guestpath="$paths"
      fi
      if [ ! -d "$hostpath" ]; then
        echo "ERROR: mount path does not exist or is not a directory: $hostpath" >&2
        exit 1
      fi
      validate_path "$hostpath" "mount path"
      validate_path "$guestpath" "mount path"
      add_mount "$hostpath" "$guestpath" "$mode"
      MASK_ROOTS+=("$guestpath")
    done

    for p in "''${MASK_PATTERNS[@]+"''${MASK_PATTERNS[@]}"}"; do
      case "$p" in
        *$'\n'*) echo "ERROR: --mask must not contain newlines: $p" >&2; exit 1 ;;
      esac
    done
    if [ ''${#MASK_PATTERNS[@]} -gt 0 ]; then
      printf '%s\n' "''${MASK_PATTERNS[@]}" > "$RUNDIR/mask-patterns"
    else
      : > "$RUNDIR/mask-patterns"
    fi
    if [ ''${#MASK_ROOTS[@]} -gt 0 ]; then
      printf '%s\n' "''${MASK_ROOTS[@]}" > "$RUNDIR/mask-roots"
    else
      : > "$RUNDIR/mask-roots"
    fi

    KERNEL_PARAMS="$(cat ${toplevel}/kernel-params) init=${toplevel}/init llmjail.mounts=$MOUNT_CMDLINE"

    # The guest has no fileSystems."/"; systemd's initrd fstab-generator
    # mounts the root from these. `rw` because systemd mounts a block-device
    # root read-only otherwise. Without a size option the tmpfs root can grow
    # to half of the guest RAM.
    if [ "$DISK_SIZE" -gt 0 ]; then
      KERNEL_PARAMS="$KERNEL_PARAMS root=/dev/vda rootfstype=ext4 rw"
    else
      KERNEL_PARAMS="$KERNEL_PARAMS root=tmpfs rootflags=mode=0755"
    fi

    if [ "$NET_FILTER" = "1" ]; then
      KERNEL_PARAMS="$KERNEL_PARAMS llmjail.net_filter=1"
    fi

    if USER_UID=''${EUID:-$(id -u)} && [[ -n "$USER_UID" ]]; then
      KERNEL_PARAMS="$KERNEL_PARAMS llmjail.user_uid=$USER_UID"
    fi

    if [ -n "$NIX_DB_SNAPSHOT" ]; then
      KERNEL_PARAMS="$KERNEL_PARAMS llmjail.nix_db_snapshot=$NIX_DB_SNAPSHOT"
    fi

    KERNEL_PARAMS="$KERNEL_PARAMS llmjail.nix_db_dump=${toplevelDbDump}/registration"

    DISK_ARGS=()
    if [ "$DISK_SIZE" -gt 0 ]; then
      truncate -s "''${DISK_SIZE}G" "$RUNDIR/disk.img"
      mkfs.ext4 -q "$RUNDIR/disk.img"
      DISK_ARGS+=("-drive" "file=$RUNDIR/disk.img,format=raw,if=virtio,discard=on")
    fi

    KVM_ARGS=()
    if [ -w /dev/kvm ]; then
      KVM_ARGS+=("-enable-kvm" "-cpu" "host")
    else
      echo "WARNING: /dev/kvm not available, falling back to emulation (slow)" >&2
      KVM_ARGS+=("-cpu" "max")
    fi

    # socat itself retries the UNIX-CONNECT until QEMU binds the socket,
    # so no polling loop is needed.
    socat -u "PIPE:$WINSIZE_FIFO" "UNIX-CONNECT:$WINSIZE_SOCK,retry=100,interval=0.1" 2>/dev/null &
    SOCAT_PID=$!
    cleanup_socat() {
      kill "$SOCAT_PID" 2>/dev/null
    }
    CLEANUP_FUNCS+=(cleanup_socat)

    # hvc0 (virtio-console) instead of ttyS0 (16550A): the UART transfers
    # output byte-at-a-time through port IO + per-byte interrupts, which
    # stutters on full-screen TUI redraws. virtio-console moves bulk frame
    # data over a virtqueue. SIGWINCH still works via the winsize side-channel
    # (TIOCSWINSZ is tty-core, driver-independent).
    #
    # -display none (not -nographic): we wire stdio explicitly via the mux
    # chardev; -nographic assumes a single serial-on-stdio and conflicts.
    # Route the kernel console to kernel.log: the first PL011 UART on ARM,
    # or the second 16550A UART on x86. Keep it separate from the tool on hvc0.
    #
    # Console output pump. QEMU's virtconsole frontend silently DROPS guest
    # output when the host-side chardev write would block (EAGAIN) - console
    # ports are never throttled, unlike virtserialport ("rather than silently
    # dropping console data on EAGAIN", QEMU hw/char/virtio-console.c; unfixed
    # as of QEMU 11.0.1). TUI redraws burst whole frames (100KB+); a
    # momentarily-full terminal pty (64KB) then loses part of the frame. The
    # `| pv -q -B 64M` pipeline fixes this: pv drains QEMU's stdout eagerly
    # into a 64MB buffer and writes to the terminal as it becomes writable,
    # so the pipe QEMU writes to never stays full and the drop path is never
    # hit. pv flushes small writes promptly (<=90ms), so interactive echo is
    # unaffected. The pipeline is foreground: when QEMU exits, the pipe
    # closes, EOF drains the tail, pv exits, and pipefail propagates QEMU's
    # status - no FIFO, no background job, no cleanup.
    # ARM virt defaults to GICv2; max also supports hosts with GICv3-only KVM.
    qemu-system-${arch} \
      ${lib.optionalString pkgs.stdenv.hostPlatform.isAarch64 "-machine virt,gic-version=max"} \
      "''${KVM_ARGS[@]}" \
      -m "$MEM" \
      -smp "$VCPU" \
      -kernel ${toplevel}/kernel \
      -initrd ${toplevel}/initrd \
      -append "$KERNEL_PARAMS" \
      -display none \
      -chardev stdio,id=cons0,mux=on,signal=off \
      -object monitor-hmp,id=mon0,chardev=cons0,readline=on \
      -device virtio-serial-pci \
      -device virtconsole,chardev=cons0,nr=0 \
      -chardev "socket,id=winsize,path=$WINSIZE_SOCK,server=on,wait=off" \
      -device virtserialport,chardev=winsize,name=llmjail.winsize \
      ${lib.optionalString pkgs.stdenv.hostPlatform.isx86_64 "-serial null"} \
      -serial file:"$RUNDIR/kernel.log" \
      -no-reboot \
      -device virtio-rng-pci \
      -nic user,model=virtio-net-pci \
      "''${SHARE_ARGS[@]}" \
      "''${DISK_ARGS[@]}" \
      | pv -q -B 64M
  '';
}
