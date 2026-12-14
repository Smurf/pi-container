#!/usr/bin/env bash
# Verify OpenSSH's effective configuration using the real container entrypoint.
set -euo pipefail
cd "$(dirname "$0")/.."
image="${1:-localhost/pi-fedora45}"
staging="$(mktemp -d)"
trap 'rm -rf -- "$staging"' EXIT
printf 'Host *\n    StrictHostKeyChecking yes\n    Port 2222\n' > "$staging/config"

check() {
    local expected="$1"
    shift
    # ssh -G prints effective settings without making a network connection.
    printf '%s\n' 'set -e' "ssh -G example.invalid 2>/dev/null | grep -qx 'stricthostkeychecking $expected'" \
        "ssh -G example.invalid 2>/dev/null | grep -qx 'port 2222'" |
        ./pi-run.sh --image "$image" --network none --no-env-file --no-provider-keys \
            --ssh-dir "$staging" --shell "$@"
}

# Even an explicitly forwarded internal environment variable cannot enable the
# insecure mode without the launcher option.
export PI_SSH_DISABLE_STRICT_HOST_KEY_CHECKING=1
check true --env PI_SSH_DISABLE_STRICT_HOST_KEY_CHECKING
check false --no-strict-host-key-checking
printf '%s\n' 'SSH configuration test passed'
