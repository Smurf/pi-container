#!/usr/bin/env bash
# Verify staging roots are loaded by Python and Node only when opted in.
set -euo pipefail
cd "$(dirname "$0")/.."
image="${1:-localhost/pi-fedora45}"
check() {
    export EXPECT_STAGING="$1"
    shift
    ./pi-run.sh --image "$image" --network none --no-env-file --no-provider-keys \
        --env EXPECT_STAGING --shell "$@" <<'EOF'
set -e
python3 - <<'PY'
import glob, hashlib, os, ssl

fingerprint = lambda der: hashlib.sha256(der).hexdigest()
roots = set()
for path in glob.glob('/usr/local/share/pi-ca/letsencrypt-staging/*.pem'):
    with open(path) as f:
        roots.add(fingerprint(ssl.PEM_cert_to_DER_cert(f.read())))
assert len(roots) == 4
loaded = {fingerprint(der) for der in ssl.create_default_context().get_ca_certs(binary_form=True)}
# OpenSSL loads hashed CA directories lazily, so include their contents when
# inspecting effective trust rather than relying only on get_ca_certs().
capath = ssl.get_default_verify_paths().capath
if capath:
    for path in glob.glob(os.path.join(capath, '*')):
        try:
            with open(path) as f:
                loaded.add(fingerprint(ssl.PEM_cert_to_DER_cert(f.read())))
        except (OSError, ValueError):
            pass
normal = {fingerprint(der) for der in ssl.create_default_context(
    cafile='/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem').get_ca_certs(binary_form=True)}
assert normal <= loaded, 'ordinary system roots missing'
assert len(roots & loaded) == (4 if os.environ['EXPECT_STAGING'] == '1' else 0)
PY
node <<'JS'
const { getCACertificates } = require('node:tls');
const { X509Certificate } = require('node:crypto');
const fs = require('node:fs');
const dir = '/usr/local/share/pi-ca/letsencrypt-staging';
const roots = fs.readdirSync(dir).filter(f => f.endsWith('.pem'))
  .map(f => new X509Certificate(fs.readFileSync(`${dir}/${f}`)).fingerprint256);
const loaded = new Set(getCACertificates('default').map(c => new X509Certificate(c).fingerprint256));
if (roots.length !== 4 || roots.filter(f => loaded.has(f)).length !== (process.env.EXPECT_STAGING === '1' ? 4 : 0)) {
  throw new Error('Unexpected Node staging root trust');
}
JS
EOF
}
check 0
check 1 --trust-letsencrypt-staging
printf '%s\n' 'TLS staging trust test passed'
