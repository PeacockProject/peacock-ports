# shellcheck shell=sh
# gmp 6.3.0 predates C23. Its configure probe declares `void g(){}` and then
# calls g() with arguments, which a C23 compiler rejects ("too many arguments
# to function 'g'"). GCC 15+ defaults to -std=gnu23, so pin the C dialect for
# the configure probe and the library build. Revisit when GMP ships a release
# with C23-clean probes.
configure() {
  CFLAGS="${CFLAGS:--O2} -std=gnu17"
  export CFLAGS
  default_configure
}
