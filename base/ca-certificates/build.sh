# shellcheck shell=sh
# ca-certificates — the bundle is vendored in the port so package assembly
# never depends on a live network fetch of trust data. Update the file and
# version together when a new Mozilla bundle is published.

package() {
  install -d "$pkgdir/etc/ssl/certs"
  install -m 0644 cacert.pem "$pkgdir/etc/ssl/certs/ca-certificates.crt"
  ln -sf ca-certificates.crt "$pkgdir/etc/ssl/certs/cert.pem"
  ln -sf certs/ca-certificates.crt "$pkgdir/etc/ssl/cert.pem"
}
