#!/bin/bash

set -euo pipefail

if [[ $(id -u) != 0 ]]; then
	echo "This script must be run as root. Please use sudo." >&2
	exit 1
fi

# main paths
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPOSITORY_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)

# package configuration
ARCH="all"
XDMA_VERSION="2025.2"
XDMA_COMMIT="b8466090b4e812e191da9e9305ffb11cb7ace768"
PACKAGE_VERSION="${DKMS_PACKAGE_VERSION:-${XDMA_VERSION}-1}"
dpkg --validate-version "$PACKAGE_VERSION"
PACKAGE_NAME="mrs-fpga-dkms"
PACKAGE_FILENAME="${PACKAGE_NAME}_${PACKAGE_VERSION}_${ARCH}.deb"
PACKAGE_FILE="$REPOSITORY_ROOT/$PACKAGE_FILENAME"

WORK_ROOT=$(mktemp -d -t mrs-fpga-dkms-build-XXXXXXXX)
SOURCE_ROOT="$WORK_ROOT/dma_ip_drivers"
PACKAGE_ROOT="$WORK_ROOT/package"
trap 'rm -rf -- "$WORK_ROOT"' EXIT
mkdir -p "$PACKAGE_ROOT/DEBIAN"

# prepare apt
apt-get -y update
apt-get -y install git debhelper

# Select the distribution packages that track kernel headers.
HEADER_DEPENDS=$(
	export LC_ALL=C

	# OEM, cloud and custom-kernel repositories can supply their tracking package.
	if [[ -n ${XDMA_HEADER_DEPENDS:-} ]]; then
		if [[ $XDMA_HEADER_DEPENDS == *$'\n'* || $XDMA_HEADER_DEPENDS == *$'\r'* ]]; then
			echo "XDMA_HEADER_DEPENDS must be one Debian dependency field." >&2
			exit 1
		fi
		printf '%s\n' "$XDMA_HEADER_DEPENDS"
		exit 0
	fi

	source /etc/os-release
	case ${ID:-} in
		ubuntu)
			tracking="linux-headers-generic"
			hwe="linux-headers-generic-hwe-${VERSION_ID:?Missing Ubuntu VERSION_ID}"
			candidate=$(apt-cache policy "$hwe" | awk '/Candidate:/ {print $2; exit}')
			if [[ -n $candidate && $candidate != '(none)' ]]; then
				# Track both HWE and GA kernel header updates.
				tracking="$hwe, $tracking"
			fi
			printf '%s\n' "$tracking"
			;;
		debian)
			echo 'linux-headers-amd64 | linux-headers-arm64 | linux-headers'
			;;
		*)
			echo "Unknown header tracking for ${ID:-unknown}; set XDMA_HEADER_DEPENDS explicitly." >&2
			exit 1
			;;
	esac
)

# clone XDMA repo
git init --quiet "$SOURCE_ROOT"
git -C "$SOURCE_ROOT" remote add origin https://github.com/Xilinx/dma_ip_drivers.git
git -C "$SOURCE_ROOT" fetch --depth 1 origin "$XDMA_COMMIT"
git -C "$SOURCE_ROOT" checkout --quiet --detach FETCH_HEAD
RESOLVED_XDMA_COMMIT=$(git -C "$SOURCE_ROOT" rev-parse HEAD)
if [[ "$RESOLVED_XDMA_COMMIT" != "$XDMA_COMMIT" ]]; then
	echo "XDMA source verification failed: expected $XDMA_COMMIT, got $RESOLVED_XDMA_COMMIT" >&2
	exit 1
fi

# add XDMA sources to package and DKMS
XDMA_USR_SRC="/usr/src/xdma-$XDMA_VERSION"
mkdir -p "$PACKAGE_ROOT$XDMA_USR_SRC"
cp "$SOURCE_ROOT"/XDMA/linux-kernel/xdma/* "$PACKAGE_ROOT$XDMA_USR_SRC/"
cp "$SOURCE_ROOT/XDMA/linux-kernel/include/libxdma_api.h" "$PACKAGE_ROOT$XDMA_USR_SRC/"
cat > "$PACKAGE_ROOT$XDMA_USR_SRC/dkms.conf" <<EOF
PACKAGE_NAME="xdma"
PACKAGE_VERSION="$XDMA_VERSION"
BUILT_MODULE_NAME[0]="xdma"
DEST_MODULE_LOCATION[0]="/updates"
AUTOINSTALL="yes"
# Retained headers without a kernel image do not need automatic builds.
if [[ \$kernelver != "\$(uname -r)" && ! -e /boot/vmlinuz-\$kernelver ]]; then
	AUTOINSTALL=""
fi
EOF
chmod 644 "$PACKAGE_ROOT$XDMA_USR_SRC/dkms.conf"

# add udev rules and modules-load configuration
mkdir -p "$PACKAGE_ROOT/etc/modules-load.d" "$PACKAGE_ROOT/etc/udev/rules.d"
echo xdma > "$PACKAGE_ROOT/etc/modules-load.d/xdma.conf"
echo 'KERNEL=="xdma*" MODE="0777"' > "$PACKAGE_ROOT/etc/udev/rules.d/60-xdma.rules"
chmod 644 "$PACKAGE_ROOT/etc/modules-load.d/xdma.conf" "$PACKAGE_ROOT/etc/udev/rules.d/60-xdma.rules"

# package control file
cat > "$PACKAGE_ROOT/DEBIAN/control" <<EOF
Package: $PACKAGE_NAME
Version: $PACKAGE_VERSION
Section: admin
Priority: optional
Architecture: $ARCH
Maintainer: Vojtech Vrba <vrba.vojtech@fel.cvut.cz>
Depends: dkms (>= 2.1.0.0), $HEADER_DEPENDS, udev, build-essential
Description: Xilinx XDMA DKMS for MRS UAV system
EOF

# Generate the package lifecycle hooks.
cat > "$PACKAGE_ROOT/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e

case "${1:-}" in
	configure) ;;
	*) exit 0 ;;
esac

# Prepare the running kernel and newest installed image for the next boot.
# Header directories can remain after their kernel images are removed.
if [ ! -f /etc/dkms/no-autoinstall ]; then
	current_kernel=$(uname -r)
	newest_kernel=$(
		for kernel_path in /lib/modules/*; do
			kernel=${kernel_path##*/}
			[ "$kernel" = "$current_kernel" ] || [ -e "/boot/vmlinuz-$kernel" ] || continue
			printf '%s\n' "$kernel"
		done | sort -V | tail -n 1
	)
	set -- "$current_kernel"
	if [ -n "$newest_kernel" ] && [ "$newest_kernel" != "$current_kernel" ]; then
		set -- "$@" "$newest_kernel"
	fi
	# Replace this source version's builds when upgrading, preserving the live
	# module. DKMS handles signing, module installation and depmod for each target.
	if [ -d /var/lib/dkms/xdma/@XDMA_VERSION@ ]; then
		dkms remove -m xdma -v @XDMA_VERSION@ --all
	fi
	dkms add -m xdma -v @XDMA_VERSION@
	for kernel do
		if [ ! -f "/lib/modules/$kernel/build/Module.symvers" ]; then
			echo "Kernel $kernel: xdma build deferred until its headers are installed."
			continue
		fi
		echo "Installing xdma DKMS for $kernel..."
		dkms install -m xdma -v @XDMA_VERSION@ -k "$kernel"
	done
fi

# Do not unload a live driver on upgrade. Runtime activation is best effort:
# package installation must also work in a chroot or with Secure Boot restrictions.
if [ -d "/lib/modules/$(uname -r)" ] && [ ! -f /etc/dkms/no-autoinstall ]; then
	if ! modprobe xdma; then
		echo "Warning: xdma installed but could not be loaded; check Secure Boot and modprobe diagnostics." >&2
	elif [ -d /sys/module/xdma ] && [ ! -f /sys/module/xdma/version ]; then
		echo "Warning: the platform xdma driver is already loaded; reboot to select the installed PCIe XDMA driver." >&2
	fi
fi

if command -v udevadm >/dev/null 2>&1 && udevadm control --reload-rules 2>/dev/null; then
	udevadm trigger --subsystem-match=xdma || \
		echo "Warning: xdma udev trigger failed; rules will apply on the next device event." >&2
fi
POSTINST
cat > "$PACKAGE_ROOT/DEBIAN/prerm" <<'PRERM'
#!/bin/sh
set -e

case "${1:-}" in
	remove|deconfigure)
		if [ -d /var/lib/dkms/xdma/@XDMA_VERSION@ ]; then
			dkms remove -m xdma -v @XDMA_VERSION@ --all
		fi
		;;
esac
PRERM
cat > "$PACKAGE_ROOT/DEBIAN/postrm" <<'POSTRM'
#!/bin/sh
set -e

case "${1:-}" in
	remove|purge)
		if command -v dkms >/dev/null 2>&1 && [ -d /var/lib/dkms/xdma/@XDMA_VERSION@ ]; then
			dkms remove -m xdma -v @XDMA_VERSION@ --all
		fi
		if command -v udevadm >/dev/null 2>&1 && udevadm control --reload-rules 2>/dev/null; then
			udevadm trigger --subsystem-match=xdma || \
				echo "Warning: xdma udev trigger failed." >&2
		fi
		;;
esac
POSTRM
for script in postinst prerm postrm; do
	sed -i "s/@XDMA_VERSION@/$XDMA_VERSION/g" "$PACKAGE_ROOT/DEBIAN/$script"
	chmod 755 "$PACKAGE_ROOT/DEBIAN/$script"
done
find "$PACKAGE_ROOT/etc" -type f | sed "s#^$PACKAGE_ROOT##" | sort > "$PACKAGE_ROOT/DEBIAN/conffiles"
(
	cd "$PACKAGE_ROOT"
	find . -type f ! -path './DEBIAN/*' -print0 | xargs -0 md5sum > ./DEBIAN/md5sums
)

# build package
dpkg-deb --root-owner-group --build "$PACKAGE_ROOT" "$PACKAGE_FILE"
if [[ -d /var/tmp ]]; then
	cp "$PACKAGE_FILE" "/var/tmp/$PACKAGE_FILENAME"
	chmod 644 "/var/tmp/$PACKAGE_FILENAME"
fi
stat "$PACKAGE_FILE"
dpkg-deb --info "$PACKAGE_FILE"
echo "APT validation copy: /var/tmp/$PACKAGE_FILENAME"
