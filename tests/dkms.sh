#!/bin/bash
set -euo pipefail
# Check check_dkms_modules with the real dkms on a DKMS tree in a temporary
# directory. dkms status reads such a tree without root and without building.

source "$(dirname "$0")/../common/lib.sh"
if ! real_dkms=$(command -v dkms); then
  echo 'tests/dkms.sh: dkms is not installed, skipping.' >&2
  exit 0
fi
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
tree="$work/var/lib/dkms"
sources="$work/usr/src"
module_dir="$work/usr/lib/modules"
arch=$(uname -m)
linux=6.18.1-arch1-1
lts=6.12.60-1-lts

# check_dkms_modules calls plain dkms. Point that at the test tree.
mkdir -p "$work/bin"
cat > "$work/bin/dkms" <<EOF
#!/bin/bash
exec "$real_dkms" --dkmstree "$tree" --sourcetree "$sources" --installtree "$module_dir" "\$@"
EOF
chmod 755 "$work/bin/dkms"
PATH="$work/bin:$PATH"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  if [[ -s $work/out ]]; then sed 's/^/  check: /' "$work/out" >&2; fi
  exit 1
}

# add_source NAME VERSION creates the sources that a DKMS package installs.
add_source() {
  mkdir -p "$sources/$1-$2"
  cat > "$sources/$1-$2/dkms.conf" <<EOF
PACKAGE_NAME="$1"
PACKAGE_VERSION="$2"
BUILT_MODULE_NAME[0]="$1"
DEST_MODULE_LOCATION[0]="/kernel/drivers/misc"
# As in real files: a command and a variable that only dkms sets.
MAKE[0]="make -j\$(nproc) KERNEL_UNAME=\${kernelver} modules"
AUTOINSTALL="yes"
EOF
}

# register, build and install_module leave the tree as dkms add, dkms build
# and dkms install do.
register() {
  mkdir -p "$tree/$1/$2"
  ln -sfn "$sources/$1-$2" "$tree/$1/$2/source"
}

build() {
  register "$1" "$2"
  mkdir -p "$tree/$1/$2/$3/$arch/module"
  echo "$1 $2 $3" > "$tree/$1/$2/$3/$arch/module/$1.ko"
}

install_module() {
  build "$@"
  mkdir -p "$module_dir/$3/updates/dkms"
  cp "$tree/$1/$2/$3/$arch/module/$1.ko" "$module_dir/$3/updates/dkms/$1.ko"
  ln -sfn "$2/$3/$arch" "$tree/$1/kernel-$3-$arch"
}

# reset creates both kernels with headers, a kernel without headers and two
# modules that are installed for both kernels with headers.
reset() {
  rm -rf -- "$tree" "$sources" "$module_dir"
  mkdir -p "$tree" "$sources" "$module_dir/$linux/build" "$module_dir/$lts/build" "$module_dir/6.17.9-arch1-1/kernel"
  add_source nvidia 580.105.08
  add_source vboxhost 7.2.4_OSE
  install_module nvidia 580.105.08 "$linux"
  install_module nvidia 580.105.08 "$lts"
  install_module vboxhost 7.2.4_OSE "$linux"
  install_module vboxhost 7.2.4_OSE "$lts"
}

check() {
  status=0
  check_dkms_modules "$sources" "$module_dir" > "$work/out" 2>&1 || status=$?
}

expect_pass() {
  check
  [[ $status == 0 && ! -s $work/out ]] || fail "$1: expected no complaint"
}

# expect_fail NAME LINE... expects exactly the given complaints.
expect_fail() {
  local name=$1 line
  shift
  check
  [[ $status == 1 ]] || fail "$name: exit status $status, expected 1"
  for line in "$@"; do
    grep -Fq -- "$line" "$work/out" || fail "$name: missing complaint '$line'"
  done
  [[ $(wc -l < "$work/out") == "$#" ]] || fail "$name: expected $# complaints"
}

# The states that real dkms reports for the test tree, so that a change of
# its output shows up here and not during an installation.
reset
[[ $(dkms status nvidia/580.105.08 -k "$lts") == "nvidia/580.105.08, $lts, $arch: installed" ]] ||
  fail "unexpected dkms status of an installed module: $(dkms status nvidia/580.105.08 -k "$lts")"
rm "$tree/vboxhost/kernel-$lts-$arch"
[[ $(dkms status vboxhost/7.2.4_OSE -k "$lts") == "vboxhost/7.2.4_OSE, $lts, $arch: built" ]] ||
  fail "unexpected dkms status of a built module: $(dkms status vboxhost/7.2.4_OSE -k "$lts")"
rm -r "$tree/vboxhost/7.2.4_OSE/$lts"
[[ $(dkms status vboxhost/7.2.4_OSE -k "$lts") == 'vboxhost/7.2.4_OSE: added' ]] ||
  fail "unexpected dkms status of an added module: $(dkms status vboxhost/7.2.4_OSE -k "$lts")"

# No DKMS sources at all, as on the notebooks.
reset
rm -rf -- "${sources:?}"/* "${tree:?}"/*
expect_pass 'no sources'

# Both modules are installed for both kernels with headers. The kernel
# without headers gets no modules and no complaint.
reset
expect_pass 'all installed'

# dkms adds a note for modules that replaced one of the kernel package.
mkdir -p "$tree/nvidia/original_module/$linux/$arch"
[[ $(dkms status nvidia/580.105.08 -k "$linux") == *': installed (Original modules exist)' ]] ||
  fail "unexpected dkms status with original modules: $(dkms status nvidia/580.105.08 -k "$linux")"
expect_pass 'original modules'

# The build for one kernel failed: the module is only registered there.
reset
rm -r "$tree/vboxhost/kernel-$lts-$arch" "$tree/vboxhost/7.2.4_OSE/$lts"
expect_fail 'not built for one kernel' "DKMS did not install vboxhost/7.2.4_OSE for kernel $lts."

# Built but not installed.
reset
rm "$tree/vboxhost/kernel-$linux-$arch"
expect_fail 'built only' "DKMS did not install vboxhost/7.2.4_OSE for kernel $linux."

# Sources that dkms never registered, so dkms status does not list them.
reset
add_source v4l2loopback 0.15.0
[[ -z $(dkms status | grep v4l2loopback || true) ]] || fail 'dkms lists the unregistered module'
expect_fail 'never registered' "DKMS did not install v4l2loopback/0.15.0 for kernel $linux." \
  "DKMS did not install v4l2loopback/0.15.0 for kernel $lts."

# An older version is still installed, the current sources are not.
reset
add_source nvidia 590.44.01
expect_fail 'old version only' "DKMS did not install nvidia/590.44.01 for kernel $linux." \
  "DKMS did not install nvidia/590.44.01 for kernel $lts."

# A dkms.conf without a version.
reset
sed -i '/^PACKAGE_VERSION=/d' "$sources/vboxhost-7.2.4_OSE/dkms.conf"
expect_fail 'no version' "Cannot read the module name and version from $sources/vboxhost-7.2.4_OSE/dkms.conf."
