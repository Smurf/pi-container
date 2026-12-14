# Let's Encrypt staging roots

These self-signed test roots were obtained from the official
[staging environment documentation](https://letsencrypt.org/docs/staging-environment/).
They are not installed in the system trust store. Check the upstream list and
fingerprints when updating them; these roots can change or expire.

| File | Source | SHA-256 certificate fingerprint |
|---|---|---|
| `letsencrypt-stg-root-x1.pem` | https://letsencrypt.org/certs/staging/letsencrypt-stg-root-x1.pem | `E70570A989F8565AABDF7CAE27ABD1621872D6A3F811E3FEF27E3DBA02912198` |
| `letsencrypt-stg-root-x2.pem` | https://letsencrypt.org/certs/staging/letsencrypt-stg-root-x2.pem | `9B2A339FE6A3E85585C4CD75536CB8C1CF7CD603B9A64BEC2521858AE48DA85D` |
| `root-ye.pem` | https://letsencrypt.org/certs/staging/gen-y/root-ye.pem | `B59BFC0BA52DAF849853B7324A91E82F031DB3397F35644157352CDE6384B56C` |
| `root-yr.pem` | https://letsencrypt.org/certs/staging/gen-y/root-yr.pem | `EF115FB59E040FF39D15FD8F3EF54063C704321D83CB081213272F77D3091672` |

Upstream warns that staging roots are not audited to production standards and
must not be trusted for ordinary browsing or other non-testing activities.
