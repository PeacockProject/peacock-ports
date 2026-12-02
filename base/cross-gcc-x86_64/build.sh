# shellcheck shell=sh
# Used when an aarch64 host builds x86_64 packages without qemu. Freestanding,
# like the other glibc-target cross compilers.
cross_libc=glibc
cross_triple=x86_64-pc-linux-gnu
cross_gcc_configure_args=""
