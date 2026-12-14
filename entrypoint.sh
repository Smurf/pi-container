#!/usr/bin/env bash
#
# pi container entrypoint.
#
# Runs as an unprivileged user inside the container. It:
#   1. Makes sure $HOME exists and is writable.
#   2. If the launcher staged SSH material read-only under /run/pi-ssh, copies
#      it into ~/.ssh with the strict permissions ssh requires. Because the
#      launcher mounts $HOME as a tmpfs, the keys live only in memory and never
#      touch the container's disk layer.
#   3. Execs the requested command (default: pi).
#
set -euo pipefail

HOME="${HOME:-/home/pi}"
export HOME
SSH_STAGING="${PI_SSH_STAGING:-/run/pi-ssh}"

# Ensure the home directory exists. (The launcher mounts it as a tmpfs, so it
# is already present and world-writable; we only create it if missing.)
mkdir -p "$HOME" 2>/dev/null || true

setup_ssh() {
    # Nothing to do if no SSH material was staged.
    [ -d "$SSH_STAGING" ] || return 0
    # Only act when the staging directory actually contains files.
    local found=0 f
    for f in "$SSH_STAGING"/*; do
        [ -e "$f" ] && { found=1; break; }
    done
    [ "$found" -eq 1 ] || return 0

    mkdir -p "$HOME/.ssh"
    chmod 0700 "$HOME/.ssh"

    local base
    for f in "$SSH_STAGING"/*; do
        [ -e "$f" ] || continue
        [ -d "$f" ] && continue
        base="$(basename "$f")"
        cp "$f" "$HOME/.ssh/$base"
        # Private keys and most files: owner read/write only.
        chmod 0600 "$HOME/.ssh/$base"
    done

    # ssh tolerates (and some setups expect) group/world-readable known_hosts
    # and config; relax those specific files.
    local h
    for h in known_hosts known_hosts2 config; do
        [ -f "$HOME/.ssh/$h" ] && chmod 0644 "$HOME/.ssh/$h"
    done

    # Always report success: the relax loop above ends on a test that is false
    # when a given file was not staged, and we must not let `set -e` treat that
    # as a fatal error.
    return 0
}

setup_ssh

# Put this first: OpenSSH uses the first obtained value for each option. This
# therefore also applies to staged per-host config entries unless the caller
# explicitly overrides it on the ssh command line or uses another config file.
if [ "${PI_SSH_DISABLE_STRICT_HOST_KEY_CHECKING:-0}" = 1 ]; then
    (
        umask 077
        mkdir -p "$HOME/.ssh"
        chmod 0700 "$HOME/.ssh"
        tmp_config="$(mktemp "$HOME/.ssh/config.XXXXXXXX")"
        trap 'rm -f -- "$tmp_config"' EXIT
        {
            printf 'Host *\n    StrictHostKeyChecking no\n\n'
            if [ -f "$HOME/.ssh/config" ]; then
                cat "$HOME/.ssh/config"
            fi
        } > "$tmp_config"
        mv -f -- "$tmp_config" "$HOME/.ssh/config"
    )
fi

# If the launcher forwarded an SSH agent socket, SSH_AUTH_SOCK is already in the
# environment and ssh will use it; nothing extra to do here.

if [ "$#" -gt 0 ]; then
    exec "$@"
else
    exec pi
fi