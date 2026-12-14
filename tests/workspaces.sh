#!/usr/bin/env bash
# Check the launcher's workspace selection through the actual container.
set -euo pipefail
cd "$(dirname "$0")/.."
launcher="$PWD/pi-run.sh"
image="${1:-localhost/pi-fedora45}"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/kube" "$tmp/a/project" "$tmp/b/project"

check() {
    local expected="$1" actual
    shift
    actual=$(printf '%s\n' 'pwd' | "$launcher" --image "$image" --network none \
        --no-env-file --no-provider-keys --shell "$@")
    if [ "$actual" != "$expected" ]; then
        printf 'expected workdir %s, got %s\n' "$expected" "$actual" >&2
        return 1
    fi
}

# Explicit mounts are auxiliary when a positional project is supplied.
check /workspace/project --workspace "$tmp/kube:ro" "$tmp/a/project"
# With only explicit mounts, preserve the existing first-workspace behavior.
check /workspace/kube --workspace "$tmp/kube:ro" --workspace "$tmp/a/project"
# The chosen index must refer to the disambiguated destination.
check /workspace/project-2 --workspace "$tmp/a/project" "$tmp/b/project"
# The invocation directory wins regardless of argument order or spelling.
(cd "$tmp/a/project" && check /workspace/project "$tmp/kube" "$PWD")
(cd "$tmp/a/project" && check /workspace/project --workspace "$PWD" "$tmp/kube")
# Relative positional paths and arguments after -- are supported.
(cd "$tmp/a/project" && check /workspace/project --workspace "$tmp/kube:ro" -- .)

printf '%s\n' 'Workspace selection test passed'
