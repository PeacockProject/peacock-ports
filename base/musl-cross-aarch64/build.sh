# shellcheck shell=sh
# musl cross toolchain: binutils, GCC stage 1, target musl, final GCC. Carries
# a self-contained /usr/aarch64-linux-musl sysroot; does not touch the host
# glibc. The wrapper names are installed only when this target matches the
# build architecture, so multiple musl-cross packages can coexist.
cross_libc=musl
cross_triple=aarch64-linux-musl
cross_gcc_configure_args=""
