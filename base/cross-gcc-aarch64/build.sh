# shellcheck shell=sh
# Full aarch64 glibc cross toolchain: binutils, target Linux UAPI headers,
# target glibc sysroot under /usr/aarch64-linux-gnu, then GCC stage 1/final.
# The same compiler still builds freestanding device kernels with
# -ffreestanding/-nostdlib; the target sysroot is simply present for userspace.
cross_libc=glibc
cross_full=1
cross_triple=aarch64-linux-gnu
cross_gcc_configure_args=""
