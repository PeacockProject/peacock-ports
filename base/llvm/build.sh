# shellcheck shell=sh
# llvm — unpack the official LLVM release and expose the compiler/linker set
# under /usr/bin. The tarball carries a top-level LLVM-19.1.7-Linux-X64/
# directory, so prepare() extracts it verbatim.

prepare() {
  tar -xJf LLVM-19.1.7-Linux-X64.tar.xz
}

package() {
  src="$builddir/LLVM-19.1.7-Linux-X64"
  dest="$pkgdir/usr/lib/llvm-19"
  mkdir -p "$dest/bin" "$dest/lib" "$pkgdir/usr/bin"

  # Keep the compiler, linker, and ELF/binutils replacements. The release
  # ships a much larger bin/ (clangd, lldb, flang, mlir, ...) that a build
  # tool package does not need.
  for tool in \
    clang clang++ clang-19 clang-cpp \
    ld.lld lld lld-link ld64.lld wasm-ld \
    llvm-objcopy llvm-strip llvm-ar llvm-nm llvm-ranlib \
    llvm-objdump llvm-readelf llvm-readobj llvm-size llvm-strings \
    llvm-symbolizer llvm-addr2line llvm-dwarfdump \
    llvm-as llvm-dis llvm-link llvm-lto llvm-lto2 llvm-mc \
    opt llc llvm-profdata llvm-cov; do
    [ -e "$src/bin/$tool" ] || continue
    cp -a "$src/bin/$tool" "$dest/bin/$tool"
    ln -s "../lib/llvm-19/bin/$tool" "$pkgdir/usr/bin/$tool"
  done

  # Builtin headers, compiler-rt libraries, and sanitizer runtimes. clang
  # locates this tree relative to its real path (/usr/lib/llvm-19/bin).
  cp -a "$src/lib/clang" "$dest/lib/clang"
}
