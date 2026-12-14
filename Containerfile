# Fedora 45 OCI image for running the pi coding-agent harness in a
# self-contained, hardened container.
#
# Build:
#   podman build -t localhost/pi-fedora45 -f Containerfile .
#
# Run (recommended, applies SELinux + capability hardening):
#   ./pi-run.sh [options] [workspace-dir ...]
#
# The image itself only installs software and creates an unprivileged user.
# All runtime security controls (capability dropping, SELinux labels, user
# namespace, read-only home) are applied by the pi-run.sh launcher so the same
# image can be run directly or through the hardened launcher.

FROM docker.io/library/fedora:45

# Pin the pi harness version for reproducible builds; override with
# --build-arg PI_VERSION=... if needed.
ARG PI_VERSION=1.10.0
# kubectl is supported within one minor version of the cluster's API server.
ARG KUBECTL_VERSION=1.36

# Runtime tooling for a coding agent. Kept lean but functional:
#   nodejs22/npm        -> pi runtime (pi requires node >= 22.19)
#   nodejs22-full-i18n  -> ICU data required by Intl.Segmenter in pi's TUI
#   git                 -> version control
#   ripgrep             -> fast code search
#   openssh-clients     -> ssh / ssh-keygen for SSH-key workflows
#   kubernetes client   -> kubectl for cluster workflows
#   python3, curl, tar  -> common dev utilities
RUN dnf -y --setopt=install_weak_deps=False install \
        nodejs22 nodejs22-full-i18n npm git ripgrep fd-find openssh-clients curl ca-certificates \
        "kubernetes${KUBECTL_VERSION}-client" \
        which findutils procps-ng tar gzip python3 less vim-minimal \
    && dnf clean all \
    && rm -rf /var/cache/dnf /var/cache/yum

# With weak dependencies disabled, Fedora does not install full ICU data by
# default. Without it Intl.Segmenter can segfault on keyboard input in pi.
# Fail the build if the actual runtime cannot segment grapheme clusters.
RUN node -e 'const s = [...new Intl.Segmenter("en", {granularity: "grapheme"}).segment("a👩‍💻")]; if (s.length !== 2) process.exit(1)' \
    && kubectl version --client

# Install the pi harness globally so it is self-contained in the image.
# --ignore-scripts avoids executing third-party install scripts during the
# build (supply-chain hardening). pi ships prebuilt wasm/native assets.
RUN npm install -g --ignore-scripts "@earendil-works/pi-coding-agent@${PI_VERSION}" \
    && npm cache clean --force \
    && pi --version

# Keep staging roots separate from the system trust store. pi-run.sh can opt
# into them for a run without weakening trust for ordinary sessions.
COPY certs/letsencrypt-staging/ /usr/local/share/pi-ca/letsencrypt-staging/
RUN cat /usr/local/share/pi-ca/letsencrypt-staging/*.pem > /usr/local/share/pi-ca/letsencrypt-staging-roots.pem \
    && cat /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem /usr/local/share/pi-ca/letsencrypt-staging-roots.pem > /usr/local/share/pi-ca/with-letsencrypt-staging.pem

# Dedicated unprivileged account. The launcher normally runs the container with
# --userns=keep-id as the calling host user, but this user gives the image a
# sane non-root default and home directory when it is run directly.
RUN useradd -m -u 1000 -U -s /bin/bash pi \
    && mkdir -p /workspace \
    && chmod 1777 /workspace \
    && chown -R pi:pi /home/pi

# Entrypoint prepares SSH material and execs pi (or a custom command).
COPY entrypoint.sh /usr/local/bin/pi-entrypoint
RUN chmod 0755 /usr/local/bin/pi-entrypoint

USER pi
ENV HOME=/home/pi
WORKDIR /workspace

ENTRYPOINT ["/usr/local/bin/pi-entrypoint"]
CMD ["pi"]