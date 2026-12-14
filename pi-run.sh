#!/usr/bin/env bash
#
# pi-run.sh — hardened launcher for the pi coding-agent container.
#
# Runs the pi harness inside the Fedora 45 OCI image built from ./Containerfile
# with a security-focused runtime configuration:
#
#   * rootless Podman + user namespace (--userns=keep-id) so the container
#     process runs as your unprivileged host user, never as real root.
#   * --cap-drop=ALL  : drop every Linux capability (sys_cap hardening).
#   * --security-opt no-new-privileges=true : block setuid escalation.
#   * SELinux : the container is confined to the container_t domain and every
#     bind mount is relabeled with :z so the confined domain can access it.
#   * Ephemeral, world-writable tmpfs home so credentials/sessions never hit
#     disk unless you ask for them to persist.
#   * Read-only container root filesystem by default (--read-only), with the
#     only writable areas being tmpfs /tmp, /var/tmp, $HOME and the workspace
#     bind mounts. Disable with --writable-rootfs if a tool needs otherwise.
#
# Usage:
#   ./pi-run.sh [options] [WORKSPACE_DIR ...]
#
# Run `./pi-run.sh --help` for the full option list.
#
set -euo pipefail

PROG="$(basename "$0")"
# Directory containing this script; used to auto-load a sibling .env file.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
IMAGE="${PI_CONTAINER_IMAGE:-localhost/pi-fedora45}"
NETWORK=""                      # empty = Podman default network
SSH_DIR=""                      # host directory staged read-only
KNOWN_HOSTS=""                  # optional single known_hosts file
SSH_AGENT=0                     # forward host SSH agent socket
INSECURE_SSH=0                  # opt out of SSH host-key verification
TRUST_LE_STAGING=0             # opt into Let's Encrypt staging TLS roots
FORWARD_PROVIDER_KEYS=1         # auto-forward provider API keys from host env
PERSIST_AGENT=0                 # persist ~/.pi/agent in a named volume
SHELL_MODE=0                    # run a shell instead of pi (debugging)
NO_TMPFS_HOME=0                 # use a writable image home instead of tmpfs
READONLY_ROOTFS=1               # mount the container root filesystem read-only
DRY_RUN=0                       # print the podman command without running it
ENV_FILE=""                      # credentials file for podman --env-file
USE_ENV_FILE=1                   # auto-load <script-dir>/.env when present

HOST_PWD="$(pwd -P)"
PWD_WORKSPACE_INDEX=-1          # workspace matching the invocation directory
START_WORKSPACE_INDEX=-1        # first positional workspace, if any
declare -a WORKSPACES=()        # host workspace directories
declare -a WORKSPACE_RO=()      # parallel: 1 = read-only
declare -a SSH_KEY_FILES=()     # individual SSH key files to stage
declare -a EXTRA_ENV=()         # extra host env vars to forward
declare -a PI_ARGS=()           # arguments passed through to pi

# Provider credential environment variables forwarded when present on the host.
PROVIDER_KEY_VARS=(
    ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY GOOGLE_API_KEY
    DEEPSEEK_API_KEY MISTRAL_API_KEY GROQ_API_KEY XAI_API_KEY
    OPENROUTER_API_KEY CEREBRAS_API_KEY TOGETHER_API_KEY FIREWORKS_API_KEY
    AI_GATEWAY_API_KEY ZAI_API_KEY KIMI_API_KEY MOONSHOT_API_KEY
    MINIMAX_API_KEY NVIDIA_API_KEY
)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
usage() {
    cat >&2 <<EOF
${PROG} — run the pi harness in a hardened Fedora 45 container.

Usage:
  ${PROG} [options] [WORKSPACE_DIR ...]

Workspace:
  -w, --workspace DIR[:ro]  Add a host directory to the workspace (repeatable).
                            Mounted read-write at /workspace/<name>. Add ':ro'
                            to mount it read-only. Bare positional arguments are
                            treated as --workspace. If the current directory
                            is passed, it becomes the working directory;
                            otherwise the first positional workspace is used,
                            or the first --workspace if there is none.
      --ro                  Mark every workspace read-only.

SSH / credentials:
      --ssh-dir DIR         Stage a host directory of SSH files (private keys,
                            known_hosts, config) read-only into the container.
      --ssh-key FILE        Stage a single SSH file (repeatable).
      --known-hosts FILE    Stage a single known_hosts file.
      --ssh-agent           Forward the host SSH agent socket (SSH_AUTH_SOCK)
                            so private keys never enter the container. Strongest
                            option; requires a running agent on the host.
      --no-strict-host-key-checking
                            Disable SSH host-key checking (insecure; permits
                            impersonation). Enabled only for this container.
  -e, --env VAR             Forward host environment variable VAR (repeatable).
      --no-provider-keys    Do not auto-forward provider API keys (e.g.
                            ANTHROPIC_API_KEY) that are set in the host env.
      --env-file FILE       Credentials file for podman --env-file. Defaults to
                            the .env next to this script, loaded automatically.
      --no-env-file         Do not auto-load the .env next to this script.

Runtime:
      --image NAME          Container image (default: ${IMAGE}).
      --network MODE        Network mode; 'none' for a fully offline run.
      --trust-letsencrypt-staging
                            Trust Let's Encrypt staging TLS roots (testing only).
      --persist-agent       Persist ~/.pi/agent (auth, settings, sessions) in a
                            named volume across runs.
      --shell               Start a bash shell instead of pi (debugging).
      --pi ARG              Argument passed to pi (repeatable), e.g.
                            --pi -p --pi "explain this repo".
      --writable-rootfs     Do NOT mount the root filesystem read-only.
      --dry-run             Print the assembled podman command and exit.
  -h, --help                Show this help.

Examples:
  # Run pi in the current directory with your Anthropic key from the env:
  ${PROG} .

  # Several projects, one read-only, plus SSH deploy keys:
  ${PROG} -w ~/src/api -w ~/src/web:ro --ssh-dir ~/.ssh

  # Offline, agent-forwarded SSH, persistent login:
  ${PROG} --network none --ssh-agent --persist-agent ~/src/api
EOF
}

die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
info() { printf '%s: %s\n' "$PROG" "$*" >&2; }

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
require_arg() { [ "$#" -ge 2 ] && [ -n "$2" ] || die "option $1 requires an argument"; }

add_workspace() { # dir[:ro]
    local spec="$1" ro=0 dir="$1"
    if [ "$RO_ALL" -eq 1 ]; then ro=1; fi
    case "$spec" in
        *:ro) dir="${spec%:ro}"; ro=1 ;;
    esac
    [ -d "$dir" ] || die "workspace '$dir' is not a directory"
    # Podman bind mounts need absolute source paths; resolving here also makes
    # '.', '..', and trailing slashes produce sensible container mount names.
    dir="$(cd -- "$dir" && pwd -P)" || die "cannot resolve workspace '$dir'"
    if [ "$dir" = "$HOST_PWD" ] && [ "$PWD_WORKSPACE_INDEX" -lt 0 ]; then
        PWD_WORKSPACE_INDEX=${#WORKSPACES[@]}
    fi
    WORKSPACES+=("$dir")
    WORKSPACE_RO+=("$ro")
}

add_positional_workspace() {
    if [ "$START_WORKSPACE_INDEX" -lt 0 ]; then
        START_WORKSPACE_INDEX=${#WORKSPACES[@]}
    fi
    add_workspace "$1"
}

RO_ALL=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -w|--workspace)
            require_arg "$@"; add_workspace "$2"; shift 2 ;;
        --ro)
            RO_ALL=1; shift ;;
        --ssh-dir)
            require_arg "$@"; [ -d "$2" ] || die "--ssh-dir '$2' is not a directory"; SSH_DIR="$2"; shift 2 ;;
        --ssh-key)
            require_arg "$@"; [ -f "$2" ] || die "--ssh-key '$2' is not a file"; SSH_KEY_FILES+=("$2"); shift 2 ;;
        --known-hosts)
            require_arg "$@"; [ -f "$2" ] || die "--known-hosts '$2' is not a file"; KNOWN_HOSTS="$2"; shift 2 ;;
        --ssh-agent)
            SSH_AGENT=1; shift ;;
        --no-strict-host-key-checking)
            INSECURE_SSH=1; shift ;;
        -e|--env)
            require_arg "$@"; EXTRA_ENV+=("$2"); shift 2 ;;
        --no-provider-keys)
            FORWARD_PROVIDER_KEYS=0; shift ;;
        --env-file)
            require_arg "$@"; [ -f "$2" ] || die "--env-file '$2' not found"; ENV_FILE="$2"; shift 2 ;;
        --no-env-file)
            USE_ENV_FILE=0; shift ;;
        --image)
            require_arg "$@"; IMAGE="$2"; shift 2 ;;
        --network)
            require_arg "$@"; NETWORK="$2"; shift 2 ;;
        --trust-letsencrypt-staging)
            TRUST_LE_STAGING=1; shift ;;
        --persist-agent)
            PERSIST_AGENT=1; shift ;;
        --no-tmpfs-home)
            NO_TMPFS_HOME=1; shift ;;
        --writable-rootfs)
            READONLY_ROOTFS=0; shift ;;
        --shell)
            SHELL_MODE=1; shift ;;
        --dry-run)
            DRY_RUN=1; shift ;;
        --pi)
            require_arg "$@"; PI_ARGS+=("$2"); shift 2 ;;
        -h|--help)
            usage; exit 0 ;;
        --)
            shift
            while [ "$#" -gt 0 ]; do add_positional_workspace "$1"; shift; done
            ;;
        -*)
            die "unknown option '$1' (try --help)" ;;
        *)
            add_positional_workspace "$1"; shift ;;
    esac
done

# ---------------------------------------------------------------------------
# Validate SSH agent request
# ---------------------------------------------------------------------------
if [ "$SSH_AGENT" -eq 1 ]; then
    [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK}" ] \
        || die "--ssh-agent requested but SSH_AUTH_SOCK is not a valid socket on the host"
fi

# ---------------------------------------------------------------------------
# Build the podman command
# ---------------------------------------------------------------------------
CMD=(podman run --rm -i)
# Allocate a pseudo-TTY only when stdin is a terminal, so pi's interactive TUI
# and shells render correctly while scripted/piped runs stay clean.
if [ -t 0 ]; then
    CMD+=(-t)
fi

# --- identity & user namespace -------------------------------------------
# keep-id maps the host user to the same uid/gid inside the container, so
# bind-mounted workspace files (owned by you) remain writable, and the process
# never runs as real root.
CMD+=(--userns=keep-id --user "$(id -u):$(id -g)")

# --- capability + privilege hardening ------------------------------------
CMD+=(--cap-drop=ALL)
CMD+=(--security-opt no-new-privileges=true)

# --- home directory -------------------------------------------------------
# A tmpfs home gives a writable, in-memory, ephemeral $HOME that any uid can
# use. Credentials written there never touch disk. opt-out with --no-tmpfs-home.
if [ "$NO_TMPFS_HOME" -eq 0 ]; then
    CMD+=(--tmpfs "/home/pi:rw,mode=1777")
fi
CMD+=(--env HOME=/home/pi)

# --- read-only root filesystem --------------------------------------------
# Make the container's root filesystem read-only so the harness (or anything
# it runs) cannot modify installed software. Writable scratch space is still
# provided via tmpfs /tmp and /var/tmp; $HOME and the workspaces are separate
# writable mounts. Disable with --writable-rootfs.
if [ "$READONLY_ROOTFS" -eq 1 ]; then
    CMD+=(--read-only)
    CMD+=(--tmpfs "/tmp:rw,mode=1777")
    CMD+=(--tmpfs "/var/tmp:rw,mode=1777")
fi

# --- workspace mounts -----------------------------------------------------
declare -a WS_CONTAINER_PATHS=()
declare -A USED_NAMES=()
idx=0
for dir in "${WORKSPACES[@]:-}"; do
    [ -n "$dir" ] || continue
    base="$(basename "$dir")"
    [ "$base" != / ] || base=root
    # Disambiguate duplicate basenames so mounts do not collide.
    name="$base"; n=2
    while [ -n "${USED_NAMES[$name]:-}" ]; do
        name="${base}-${n}"; n=$((n+1))
    done
    USED_NAMES[$name]=1

    cpath="/workspace/${name}"
    ro="${WORKSPACE_RO[$idx]}"
    if [ "$ro" -eq 1 ]; then
        CMD+=(--volume "${dir}:${cpath}:ro,z")
    else
        CMD+=(--volume "${dir}:${cpath}:rw,z")
    fi
    WS_CONTAINER_PATHS+=("$cpath")
    idx=$((idx+1))
done

# --- SSH staging ----------------------------------------------------------
# Stage SSH material read-only under /run/pi-ssh; the entrypoint copies it into
# the tmpfs ~/.ssh with correct permissions (keys live in memory only).
if [ -n "$SSH_DIR" ] || [ "${#SSH_KEY_FILES[@]}" -gt 0 ] || [ -n "$KNOWN_HOSTS" ]; then
    if [ -n "$SSH_DIR" ]; then
        CMD+=(--volume "${SSH_DIR}:/run/pi-ssh:ro,z")
    else
        for k in "${SSH_KEY_FILES[@]}"; do
            CMD+=(--volume "${k}:/run/pi-ssh/$(basename "$k"):ro,z")
        done
        if [ -n "$KNOWN_HOSTS" ]; then
            CMD+=(--volume "${KNOWN_HOSTS}:/run/pi-ssh/known_hosts:ro,z")
        fi
    fi
fi

# --- SSH agent forwarding (keys stay on the host) -------------------------
if [ "$SSH_AGENT" -eq 1 ]; then
    CMD+=(--volume "${SSH_AUTH_SOCK}:${SSH_AUTH_SOCK}:ro")
    CMD+=(--env "SSH_AUTH_SOCK=${SSH_AUTH_SOCK}")
fi

# --- .env credential file (podman --env-file) -----------------------------
# Automatically load a sibling .env file (or one given via --env-file) so its
# KEY=VALUE pairs — typically provider API keys — are set inside the container.
# podman reads the file directly, so secret values never appear on the command
# line. NOTE: podman --env-file takes values literally and does NOT strip
# quotes; write KEY=value (unquoted, no `export` prefix, # starts a comment).
RESOLVED_ENV_FILE=""
if [ -n "$ENV_FILE" ]; then
    RESOLVED_ENV_FILE="$ENV_FILE"
elif [ "$USE_ENV_FILE" -eq 1 ] && [ -f "$SCRIPT_DIR/.env" ]; then
    RESOLVED_ENV_FILE="$SCRIPT_DIR/.env"
fi
if [ -n "$RESOLVED_ENV_FILE" ]; then
    if grep -qE "=[[:space:]]*[\"']" "$RESOLVED_ENV_FILE" 2>/dev/null; then
        info "warning: '$RESOLVED_ENV_FILE' has quoted values; --env-file does not strip quotes — use KEY=value unquoted"
    fi
    env_mode="$(stat -c '%a' -- "$RESOLVED_ENV_FILE" 2>/dev/null || true)"
    if [[ "$env_mode" =~ ^[0-7]{3,4}$ ]]; then
        env_go=$(( 8#${env_mode: -2} ))
        if (( env_go & 8#077 )); then
            info "warning: '$RESOLVED_ENV_FILE' (mode $env_mode) is accessible by group/other; consider: chmod 600 '$RESOLVED_ENV_FILE'"
        fi
    fi
    CMD+=(--env-file "$RESOLVED_ENV_FILE")
    info "env file:  $RESOLVED_ENV_FILE"
fi

# --- environment passthrough ---------------------------------------------
# Provider API keys already present in the host environment.
if [ "$FORWARD_PROVIDER_KEYS" -eq 1 ]; then
    forwarded=()
    for v in "${PROVIDER_KEY_VARS[@]}"; do
        if [ -n "${!v:-}" ]; then
            CMD+=(--env "$v")
            forwarded+=("$v")
        fi
    done
    if [ "${#forwarded[@]}" -gt 0 ]; then
        info "forwarding provider credentials: ${forwarded[*]}"
    fi
fi
# Explicitly requested variables.
for v in "${EXTRA_ENV[@]:-}"; do
    [ -n "$v" ] || continue
    CMD+=(--env "$v")
done

# Opt in to the bundled staging roots for common TLS clients. The combined
# bundle preserves the image's ordinary system CAs; Node uses its own CA set
# and adds the staging roots via NODE_EXTRA_CA_CERTS.
if [ "$TRUST_LE_STAGING" -eq 1 ]; then
    staging_bundle=/usr/local/share/pi-ca/with-letsencrypt-staging.pem
    CMD+=(--env "SSL_CERT_FILE=$staging_bundle")
    CMD+=(--env "CURL_CA_BUNDLE=$staging_bundle")
    CMD+=(--env "REQUESTS_CA_BUNDLE=$staging_bundle")
    CMD+=(--env "GIT_SSL_CAINFO=$staging_bundle")
    CMD+=(--env "NODE_EXTRA_CA_CERTS=/usr/local/share/pi-ca/letsencrypt-staging-roots.pem")
    info "WARNING: trusting Let's Encrypt staging CAs for this run; testing only"
fi

# Always set this explicitly, after env-file and passthrough, so only the
# launcher option can disable host-key checking.
CMD+=(--env "PI_SSH_DISABLE_STRICT_HOST_KEY_CHECKING=$INSECURE_SSH")
if [ "$INSECURE_SSH" -eq 1 ]; then
    info "WARNING: SSH host-key checking disabled; connections may be intercepted"
fi

# --- optional persistent agent directory ---------------------------------
if [ "$PERSIST_AGENT" -eq 1 ]; then
    CMD+=(--volume "pi-agent-dir:/home/pi/.pi/agent:z")
fi

# --- network --------------------------------------------------------------
if [ -n "$NETWORK" ]; then
    CMD+=(--network "$NETWORK")
fi

# --- working directory ----------------------------------------------------
if [ "${#WS_CONTAINER_PATHS[@]}" -gt 0 ]; then
    if [ "$PWD_WORKSPACE_INDEX" -ge 0 ]; then
        START_WORKSPACE_INDEX=$PWD_WORKSPACE_INDEX
    elif [ "$START_WORKSPACE_INDEX" -lt 0 ]; then
        START_WORKSPACE_INDEX=0
    fi
    CMD+=(--workdir "${WS_CONTAINER_PATHS[$START_WORKSPACE_INDEX]}")
fi

# --- image and command ----------------------------------------------------
CMD+=("$IMAGE")
if [ "$SHELL_MODE" -eq 1 ]; then
    CMD+=(/bin/bash)
else
    CMD+=(pi)
    if [ "${#PI_ARGS[@]}" -gt 0 ]; then
        CMD+=("${PI_ARGS[@]}")
    fi
fi

# ---------------------------------------------------------------------------
# Report and run
# ---------------------------------------------------------------------------
info "image:    ${IMAGE}"
info "user:     $(id -u):$(id -g) (keep-id)"
info "caps:     all dropped"
if [ "${#WORKSPACES[@]}" -gt 0 ]; then
    info "workspaces: ${WORKSPACES[*]}"
    info "workdir:  ${WS_CONTAINER_PATHS[$START_WORKSPACE_INDEX]}"
else
    info "workspaces: none (pi starts in the image's working directory)"
fi

if [ "$DRY_RUN" -eq 1 ]; then
    printf '%s\n' "${CMD[@]}" >&2
    exit 0
fi

exec "${CMD[@]}"