# pi-container

A self-contained, security-hardened OCI container for running the
[pi](https://pi.dev) coding-agent harness on **Fedora 45**.

The image bundles pi, Node.js 22 with full ICU data, git, ripgrep, fd,
kubectl, and the OpenSSH client so the
harness needs nothing from the host. The launcher (`pi-run.sh`) runs it through
rootless Podman with a deliberately restrictive runtime configuration, and gives
you explicit controls for the **workspace folders** and **SSH credentials** the
harness can see.

```
pi-container/
├── Containerfile    # Fedora 45 image definition
├── entrypoint.sh    # in-container init: stages SSH material, execs pi
├── pi-run.sh        # hardened launcher (the main interface)
├── .env.example     # provider-credentials template (.env is auto-loaded)
└── Makefile         # build / clean shortcuts
```

---

## Security model

Every run applies these controls. Together they mean the harness runs as your
**unprivileged host user**, inside an SELinux-confined namespace, with **no
Linux capabilities**, a **read-only root filesystem**, and an **ephemeral
in-memory home** — so a wrong or hostile model action is confined to the folders
and credentials you explicitly expose.

| Control | How | Why |
|---|---|---|
| Rootless + user namespace | `--userns=keep-id --user <uid>:<gid>` | The process runs as *you*, never as real root. Container `root` would only be you anyway. `keep-id` keeps your uid, so workspace files you own stay writable. |
| Drop all capabilities | `--cap-drop=ALL` | Removes every Linux capability (`sys_cap` hardening): no `chown`, `setuid`, `mount`, `net_bind_service`, etc. Verified `CapEff=0000000000000000`. |
| No privilege escalation | `--security-opt no-new-privileges=true` | Blocks setuid/setgid escalation. |
| SELinux confinement | default `container_t` domain + `:z` mount labels | The process is confined by SELinux; bind mounts are relabeled so the confined domain can access them. |
| Read-only root filesystem | `--read-only` (+ tmpfs `/tmp`, `/var/tmp`) | Installed software cannot be modified. Only tmpfs scratch, `$HOME`, and workspace mounts are writable. |
| Ephemeral home | `--tmpfs /home/pi` | Credentials, sessions, and caches live in memory and vanish on exit (unless you opt into persistence). |
| Read-only SSH staging | SSH material mounted `:ro` | The container can read staged keys but cannot alter the host copies. |
| Least-credential env | explicit `-e` / provider allowlist | Only the variables you (or the provider allowlist) name are forwarded — not the whole host environment. |

> **Scope.** The container bounds what the harness can *reach*. It does **not**
> make model output safe: within the folders and credentials you expose, pi can
> read, write, and execute freely (that is its job). Treat workspace contents and
> fetched web content as untrusted input — see pi's own
> [security guidance](https://github.com/earendil-works/pi-coding-agent/blob/main/packages/coding-agent/docs/security.md).

---

## Prerequisites

- Linux with **Podman ≥ 4** (the launcher uses `podman`; Docker also works for
  building, but the hardened flags are Podman's).
- A rootless Podman setup with `/etc/subuid` and `/etc/subgid` populated
  (standard on Fedora).
- **SELinux** enabled for the confinement above to be *enforced*. The setup also
  runs on a `permissive` or SELinux-less host, but then the SELinux layer is
  inert — check with `getenforce`.
- Outbound network access at runtime (the harness calls the model provider API),
  unless you run with `--network none`.

---

## Build

```sh
make build
# or directly:
podman build -t localhost/pi-fedora45 -f Containerfile .
```

Pin a different harness version with `make build PI_VERSION=1.11.0` or
`--build-arg PI_VERSION=...`. The default kubectl minor version is 1.36;
select another Fedora-packaged version with `make build KUBECTL_VERSION=1.35`.
kubectl is supported within one minor version of the Kubernetes API server.
After building, run `make test` for an offline interactive pseudo-terminal
smoke test.

---

## Usage

```sh
./pi-run.sh [options] [WORKSPACE_DIR ...]
```

Bare positional arguments are workspace folders. If the host's current
directory is supplied as a workspace, it becomes pi's working directory,
regardless of argument order. Otherwise the first positional folder is used,
or the first `--workspace` if there are no positional folders. If no
workspaces are supplied, pi starts in the image's working directory; the
launcher never mounts the current directory implicitly.

### Quick start

```sh
# Provide a provider credential, point pi at a project:
export ANTHROPIC_API_KEY=sk-ant-...
./pi-run.sh ~/src/my-project
```

pi starts interactively in `/workspace/my-project`. Anything it writes there is
written through to your host folder.

### Workspaces (the list of folders pi can see)

```sh
./pi-run.sh ~/src/api ~/src/web            # two folders, both read-write
./pi-run.sh -w ~/src/api -w ~/src/docs:ro  # explicit, docs read-only
./pi-run.sh -w ~/.kube:ro "$PWD"          # starts in the positional workspace
./pi-run.sh --ro ~/src/oss                 # everything read-only
```

Each folder is resolved to its physical absolute path and mounted at
`/workspace/<name>`. Duplicate basenames are disambiguated automatically
(`web`, `web-2`, …). Add `:ro` to any folder (or
`--ro` for all) to mount it read-only.

### SSH credentials

Three ways to give the harness SSH access, from strongest to most convenient:

```sh
# 1. Agent forwarding — private keys never leave the host. Strongest.
./pi-run.sh --ssh-agent ~/src/api

# 2. Stage a directory of keys/known_hosts (copied into an in-memory ~/.ssh).
./pi-run.sh --ssh-dir ~/.ssh ~/src/api

# 3. Stage individual files.
./pi-run.sh --ssh-key ~/.ssh/id_ed25519 --known-hosts ~/.ssh/known_hosts ~/src/api
```

- `--ssh-agent` requires a running agent (`SSH_AUTH_SOCK` set on the host).
- Staged files are copied into a tmpfs `~/.ssh` with correct permissions
  (private keys `0600`, `known_hosts`/`config` `0644`), so they exist **only in
  memory** and disappear when the container exits.
- If you stage keys but not `known_hosts`, the first connection to a host will
  prompt to verify it — include your `known_hosts` to avoid interactive prompts.
- `--no-strict-host-key-checking` disables SSH host-key checking inside the
  container, including for Git over SSH. This permits server impersonation and
  man-in-the-middle attacks; prefer a verified `known_hosts` file. OpenSSH may
  still write host keys to the container's `~/.ssh/known_hosts`, and explicit
  SSH command-line options or an alternative config file can override this setting.

### Kubernetes credentials

Mount a temporary, flattened copy of the current context as a read-only
workspace, and forward its container path via `KUBECONFIG`:

```sh
(
  set -e
  umask 077
  kube_dir=$(mktemp -d)
  trap 'rm -rf -- "$kube_dir"' EXIT
  kubectl config view --raw --minify --flatten > "$kube_dir/config"
  KUBECONFIG="/workspace/$(basename "$kube_dir")/config" \
    ./pi-run.sh "$PWD" --workspace "$kube_dir:ro" --env KUBECONFIG
)
```

This requires `kubectl` on the host to create the copy. The copy may contain
credentials and exists on disk until pi exits. A read-only mount does **not**
make cluster access read-only: Kubernetes RBAC determines what pi can do.
Exec-based authentication may require additional binaries or credentials in
the container, and a cluster endpoint on host `localhost` may not be reachable.

### Provider credentials

The recommended way is a `.env` file next to the launcher. `pi-run.sh` loads it
automatically via `podman --env-file`, so keys never appear on the command line:

```sh
cp .env.example .env && chmod 600 .env   # then add your keys
./pi-run.sh ~/src/api
```

`.env` uses plain `KEY=VALUE` lines — no quotes, no `export` prefix:

```text
ANTHROPIC_API_KEY=sk-ant-...
OPENAI_API_KEY=sk-...
```

Point at a different file with `--env-file PATH`, or disable auto-loading with
`--no-env-file`. See `.env.example` for the supported variable names.

Alternatively, provider API keys already exported in your host shell are
forwarded (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, …); the launcher logs the
names it forwards (never values):

```sh
OPENAI_API_KEY=sk-... ./pi-run.sh ~/src/api     # forwarded from the shell
./pi-run.sh --no-provider-keys ~/src/api        # forward none
./pi-run.sh -e MY_TOKEN -e HTTP_PROXY ~/src/api # forward extra variables
```

> If the same name is set in both your shell and `.env`, the shell value wins
> (Podman applies `-e` over `--env-file`). Use one source per key to avoid
> surprises.

Avoid `/login` inside the container: it would write a real credential into the
ephemeral home (and it is lost on exit anyway). Prefer `.env`, environment
variables, or `--persist-agent`.

### Let's Encrypt staging certificates

The image includes the four current [Let's Encrypt staging roots](https://letsencrypt.org/docs/staging-environment/),
but does **not** trust them by default. To opt in for a testing session:

```sh
./pi-run.sh --trust-letsencrypt-staging ~/src/my-project
```

Let’s Encrypt warns that staging roots are not audited like production roots.
Trusting them weakens TLS authentication for **all connections** made by
clients using the configured trust store, including provider API calls. Use
this only for testing, not ordinary sessions. Normal public CAs remain trusted.

The option configures Node, OpenSSL-based clients, curl, Git and Python
Requests via CA environment variables. It overrides any values explicitly
forwarded for `NODE_EXTRA_CA_CERTS`, `SSL_CERT_FILE`, `CURL_CA_BUNDLE`,
`GIT_SSL_CAINFO` and `REQUESTS_CA_BUNDLE`; applications using their own CA
configuration may need separate setup. The PEM files are stored in
`certs/letsencrypt-staging/` and must be updated when upstream roots change.

### Persistence, network, and one-shot runs

```sh
./pi-run.sh --persist-agent ~/src/api   # keep ~/.pi/agent (auth/settings/sessions) in a named volume
./pi-run.sh --network none ~/src/api    # fully offline (no API calls)
./pi-run.sh --pi -p "summarize this repo" ~/src/api   # one-shot, non-interactive
```

---

## Options

| Option | Description |
|---|---|
| `-w`, `--workspace DIR[:ro]` | Add a workspace folder (repeatable; also positional). |
| `--ro` | Mark every workspace read-only. |
| `--ssh-dir DIR` | Stage a host directory of SSH files read-only. |
| `--ssh-key FILE` | Stage a single SSH file (repeatable). |
| `--known-hosts FILE` | Stage a single `known_hosts` file. |
| `--ssh-agent` | Forward the host SSH agent socket (keys stay on the host). |
| `--no-strict-host-key-checking` | Disable SSH host-key checking (insecure; permits impersonation). |
| `-e`, `--env VAR` | Forward host environment variable `VAR` (repeatable). |
| `--no-provider-keys` | Do not auto-forward provider API keys. |
| `--env-file FILE` | Credentials file for `podman --env-file` (default: `.env` next to the launcher). |
| `--no-env-file` | Do not auto-load the `.env` next to the launcher. |
| `--persist-agent` | Persist `~/.pi/agent` in a named volume. |
| `--image NAME` | Container image (default `localhost/pi-fedora45`). |
| `--network MODE` | Network mode; `none` for offline. |
| `--trust-letsencrypt-staging` | Trust Let's Encrypt staging TLS roots for testing (weakens TLS). |
| `--writable-rootfs` | Do **not** mount the root filesystem read-only. |
| `--no-tmpfs-home` | Use the image's home instead of a tmpfs home. |
| `--shell` | Start a bash shell instead of pi (debugging). |
| `--pi ARG` | Argument passed to pi (repeatable). |
| `--dry-run` | Print the assembled `podman` command and exit. |
| `-h`, `--help` | Show help. |

---

## Verifying the hardening

```sh
./pi-run.sh --shell ~/src/api
```

```text
user:      pi (1000)            # your uid, not root
selinux:   container_t          # confined SELinux domain
caps eff:  0000000000000000     # all capabilities dropped
rootfs:    read-only
```

`--dry-run` prints the exact `podman` command for audit.

---

## Troubleshooting

- **Node exits with SIGSEGV / status 139 while typing** — rebuild with
  `make build`. Older images omitted Fedora's `nodejs22-full-i18n` package
  because weak dependencies were disabled; `Intl.Segmenter` can segfault
  without its ICU data. This is not caused by SSH forwarding. The image now
  checks segmentation at build time; `make test` also exercises the TUI.
- **"permission denied" on a workspace write** — the folder or a parent is not
  writable by your uid, or it was mounted `:ro`. Check `ls -ld` and the `:ro`
  suffix.
- **SELinux not confining** — `getenforce` should say `Enforcing`. In
  `Permissive`/`Disabled` the container still runs, but the SELinux layer does
  not enforce.
- **ssh prompts for host key verification** — you staged keys without
  `known_hosts`; add `--known-hosts ~/.ssh/known_hosts`.
- **`--ssh-agent` fails** — ensure an agent is running (`ssh-add -l`) and
  `SSH_AUTH_SOCK` is set. Some SELinux policies additionally require allowing
  the container domain to reach the agent socket.
- **A tool needs to write outside the allowed paths** — rerun with
  `--writable-rootfs`, or add a targeted writable mount.

## Cleanup

```sh
make clean                 # remove the image
podman volume rm pi-agent-dir   # remove persisted agent data, if used
```
