# shellcheck shell=sh
# Alias package: the actual headers are in the pinned versioned package.
# Keeping this exact name means ftr resolves `build_deps = ["linux-headers"]`
# by name instead of picking an arbitrary kernel that provides the virtual.
build() { :; }
package() { :; }
