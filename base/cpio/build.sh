# shellcheck shell=sh
# cpio 2.15 predates C23: gnulib declares xstat with an empty argument list,
# which GCC 15+ treats as taking no arguments ("too many arguments to function
# 'xstat'"). Pin the C dialect for configure probes and the build, matching the
# gmp port's workaround.
configure() {
  CFLAGS="${CFLAGS:--O2} -std=gnu17"
  export CFLAGS
  default_configure
}
