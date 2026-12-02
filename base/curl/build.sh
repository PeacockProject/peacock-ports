# shellcheck shell=sh
# curl — normal autotools source build against the target OpenSSL and zlib.
# The configure flags live in package.toml so the shared autotools driver can
# add cross --host/--build wiring. Explicit --without-* flags keep host
# pkg-config results from adding dependencies the PeacockOS rootfs does not
# carry. The CA bundle is the ca-certificates package's
# /etc/ssl/certs/ca-certificates.crt.

package() {
  default_install
}
