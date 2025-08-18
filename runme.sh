#!/bin/bash

# we don't have status code checks for each step - use "-e" with a trap instead
function error() {
	status=$?
	printf "ERROR: Line %i failed with status %i: %s\n" $BASH_LINENO $status "$BASH_COMMAND" >&2
	exit $status
}
trap error ERR
set -e

: ${DTB:=qcom/sc8280xp-microsoft-arcata.dtb}
: ${EFI_SIZE:=150M}
# Distribution for rootfs
# - debian
: ${DISTRO:=debian}
# Debian Version
# - trixie (13)
: ${DEBIAN_VERSION:=trixie}
: ${DEBIAN_ROOTFS_SIZE:=750M}
: ${APTPROXY:=}

mkdir -p build
ROOTDIR=`pwd`
PARALLEL=$(getconf _NPROCESSORS_ONLN)

#
# Kernel
#

KRELEASE=
function do_build_kernel() {
	cd $ROOTDIR/build/linux
	export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-

	# configure
	./scripts/kconfig/merge_config.sh arch/arm64/configs/defconfig $ROOTDIR/configs/linux_additions.config
	make olddefconfig
	#make menuconfig
	make savedefconfig

	# store localversion for later use
	KRELEASE=`make kernelrelease`

	# compile
	make -j${PARALLEL}

	# install
	rm -rf $ROOTDIR/images/tmp/linux
	mkdir -p $ROOTDIR/images/tmp/linux/boot/dtbs/${KRELEASE}/qcom
	make -j${PARALLEL} INSTALL_MOD_PATH=$ROOTDIR/images/tmp/linux/usr INSTALL_MOD_STRIP=1 modules_install
	cp $ROOTDIR/build/linux/arch/arm64/boot/Image $ROOTDIR/images/tmp/linux/boot/Image-${KRELEASE}
	cp $ROOTDIR/build/linux/.config $ROOTDIR/images/tmp/linux/boot/config-${KRELEASE}
	cp $ROOTDIR/build/linux/arch/arm64/boot/dts/qcom/*.dtb $ROOTDIR/images/tmp/linux/boot/dtbs/${KRELEASE}/qcom/
}

function do_pkg_kernel() {
	# package kernel individually
	rm -f "${ROOTDIR}/images/linux/linux.tar*"
	cd "${ROOTDIR}/images/tmp/linux"; tar -c --owner=root:0 -f "${ROOTDIR}/images/linux-${REPO_PREFIX}.tar" boot/* usr/lib/modules/*; cd "${ROOTDIR}"
}

function do_pkg_kernel_headers() {
	# Build external Linux Headers package for compiling modules
	cd "${ROOTDIR}/build/linux"
	rm -rf "${ROOTDIR}/images/tmp/linux-headers"
	mkdir -p ${ROOTDIR}/images/tmp/linux-headers
	tempfile=$(mktemp)
	find . -name Makefile\* -o -name Kconfig\* -o -name \*.pl > $tempfile
	find arch/arm64/include include scripts -type f >> $tempfile
	tar -c -f - -T $tempfile | tar -C "${ROOTDIR}/images/tmp/linux-headers" -xf -
	cd "${ROOTDIR}/build/linux"
	find arch/arm64/include .config Module.symvers include scripts -type f > $tempfile
	tar -c -f - -T $tempfile | tar -C "${ROOTDIR}/images/tmp/linux-headers" -xf -
	rm -f $tempfile
	unset tempfile
	cd "${ROOTDIR}/images/tmp/linux-headers"
	tar cpf "${ROOTDIR}/images/linux-headers-${REPO_PREFIX}.tar" *
}

echo "Building the kernel"
do_build_kernel
# TODO: build out-of-tree modules
depmod -b "${ROOTDIR}/images/tmp/linux/usr" -F "${ROOTDIR}/build/linux/System.map" ${KRELEASE}
do_pkg_kernel
do_pkg_kernel_headers

#
# RootFS
#

function do_build_debian() {
	mkdir -p $ROOTDIR/build/debian
	cd $ROOTDIR/build/debian

	case "${DEBIAN_VERSION}" in
		trixie)
			EXCLUDE=
		;;
		*)
			echo "Error: Unsupported Debian Version \"${DEBIAN_VERSION}\"! To proceed please add support to runme.sh."
			exit 1
		;;
	esac

	# (re-)generate only if rootfs doesn't exist or runme script has changed
	#if [ 0 -eq 1 ]; then
	if [ ! -f $DEBIAN_VERSION.ext4 ] || [[ ${ROOTDIR}/${BASH_SOURCE[0]} -nt $DEBIAN_VERSION.ext4 ]]; then
		echo Building Debian rootfs

		# use apt mirror, if available
		URL="https://deb.debian.org/debian"
		if [ ! -z "$APTPROXY" ]; then
			MIRROR="$APTPROXY/debian"
		else
			MIRROR="$URL"
		fi

		# bootstrap a first-stage rootfs
		rm -rf stage1
		fakeroot debootstrap --variant=minbase \
			--arch=arm64 --components=main,contrib,non-free-firmware \
			--foreign \
			--include=apt-transport-https,busybox,ca-certificates,curl,e2fsprogs,ethtool,fdisk,firmware-atheros,firmware-qcom-soc,i2c-tools,ifupdown,iputils-ping,isc-dhcp-client,iw,initramfs-tools,lm-sensors,localepurge,nano,net-tools,openssh-server,pciutils,psmisc,python3-cffi-backend,rfkill,sudo,systemd-boot-efi,systemd-ukify,systemd-sysv,tee-supplicant,tio,usbutils,wget,wpasupplicant,xterm,xz-utils \
			${EXCLUDE} \
			$DEBIAN_VERSION \
			stage1 \
			$MIRROR

		# prepare init-script for second stage inside VM
cat > stage1/stage2.sh << EOF
#!/bin/sh

# run second-stage bootstrap
/debootstrap/debootstrap --second-stage

# mount pseudo-filesystems
mount -vt proc proc /proc
mount -vt sysfs sysfs /sys

# configure dns
cat /proc/net/pnp > /etc/resolv.conf

# configure default locale
echo en_GB.UTF-8 UTF-8 >> /etc/locale.gen
echo "locales locales/default_environment_locale string en_GB.UTF-8" | debconf-set-selections
dpkg-reconfigure -f noninteractive locales

# clean all other locales to save space
sed -i "s;#\?\(USE_DPKG\)$;#\1;g" /etc/locale.nopurge
sed -i "s;#\?\(DONTBOTHERNEWLOCALE\)$;\1;g" /etc/locale.nopurge
sed -i "s;#\?\(NEEDSCONFIGFIRST\);en\nen_GB\nen_GB.UTF-8;g" /etc/locale.nopurge
localepurge
sed -i "s;#\?\(USE_DPKG\)$;\1;g" /etc/locale.nopurge
dpkg-reconfigure -f noninteractive localepurge

# clean documentation to save more space
find /usr/share/doc/ -type f ! -name changelog -delete

# set root password
echo "root\nroot" | passwd

# populate fstab
printf "/dev/root / ext4 defaults 0 1\\n" > /etc/fstab

# enable watchdog service
sed -i "s;[# ]*RuntimeWatchdogSec=.*\$;RuntimeWatchdogSec=30;g" /etc/systemd/system.conf

# wipe machine-id (regenerates during first boot)
echo uninitialized > /etc/machine-id

# remove apt proxy from sources.list
sed -i "s;$MIRROR;$URL;g" /etc/apt/sources.list

# clean caches
apt-get clean
rm -rf /var/lib/apt/lists/*

# delete self
rm -f /stage2.sh

# flush disk
sync

# power-off
reboot -f
EOF
		chmod +x stage1/stage2.sh

		stagesize=$(LANG=C du -B 1048576 -s stage1 | cut -f1)

		rm -f rootfs.ext4
		truncate -s $DEBIAN_ROOTFS_SIZE rootfs.ext4
		truncate -s +${stagesize}M rootfs.ext4

		# create filesystem from first stage
		fakeroot mkfs.ext4 -L rootfs -d stage1 rootfs.ext4

		qemu-system-aarch64 \
			-m 1G \
			-M virt \
			-cpu max,pauth-impdef=on,sve=on \
			-smp 4 \
			-device virtio-rng-device \
			-netdev user,id=eth0 \
			-device virtio-net-device,netdev=eth0 \
			-drive file=rootfs.ext4,if=none,format=raw,id=hd0,discard=unmap \
			-device virtio-blk-device,drive=hd0 \
			-nographic \
			-no-reboot \
			-kernel "${ROOTDIR}/images/tmp/linux/boot/Image-${KRELEASE}" \
			-append "earlycon console=ttyAMA0 root=/dev/vda rootfstype=ext4 ip=dhcp rw init=/stage2.sh"
		:


		# fix errors
		s=0
		e2fsck -fy rootfs.ext4 || s=$?
		if [ $s -ge 4 ]; then
			echo "Error: Couldn't repair generated rootfs."
			exit 1
		fi

		# shrink to desired size
		resize2fs rootfs.ext4 $DEBIAN_ROOTFS_SIZE
		truncate -s $DEBIAN_ROOTFS_SIZE rootfs.ext4

		mv rootfs.ext4 $DEBIAN_VERSION.ext4
	fi

	# export final rootfs for next steps
	ROOTFS=debian
	cp --sparse=always $DEBIAN_VERSION.ext4 $ROOTDIR/images/tmp/$ROOTFS.ext4
}

function do_firstboot_prepare_debian() {
	# prepare init-script for post-image configuration inside VM
cat > stage3.sh << EOF
#!/bin/sh

# mount pseudo-filesystems
mount -vt proc proc /proc
mount -vt sysfs sysfs /sys

# configure dns
cat /proc/net/pnp > /etc/resolv.conf

# find partition uuids
UUID_EFI=\$(blkid -s UUID /dev/vda1 | cut -d\\" -f2)
UUID_ROOTFS=\$(blkid -s UUID /dev/vda2 | cut -d\\" -f2)

# configure fstab
printf "UUID=%s / ext4 defaults 0 1\\n" \$UUID_ROOTFS > /etc/fstab
printf "UUID=%s /boot/efi vfat utf8 0 2\\n" \$UUID_EFI >> /etc/fstab

# mount efi part
mkdir -p /boot/efi
mount -v /boot/efi

# generate initrd
update-initramfs -c -k ${KRELEASE}

# generate efi bootable unified kernel image
mkdir -p /boot/efi/EFI/BOOT
ukify build --linux=/boot/Image-${KRELEASE} --initrd /boot/initrd.img-${KRELEASE} --devicetree=/boot/dtbs/${KRELEASE}/${DTB} --cmdline="earlycon log_level=9 clk_ignore_unused clk_ignore_unused root=UUID=\$UUID_ROOTFS rootwait ro" --output=/boot/efi/EFI/BOOT/BOOTAA64.EFI

# enable serial getty on usb uart
systemctl enable serial-getty@ttyUSB0

# delete self
rm -f /stage3.sh
rm -rf /tmp/*

# flush disk
sync

# power-off
reboot -f
EOF
	chmod +x stage3.sh
	e2cp -P 755 stage3.sh $ROOTDIR/images/tmp/$ROOTFS.ext4:

	# check filesystem
	e2fsck -fy $ROOTDIR/images/tmp/$ROOTFS.ext4
}

do_build_${DISTRO}
do_firstboot_prepare_${DISTRO}
if [ -z "$ROOTFS" ] || [ ! -f "$ROOTDIR/images/tmp/$ROOTFS.ext4" ]; then
	echo "Internal Error: No rootfs was generated!"
	exit 1
fi
ROOTFS_SIZE=$(stat -c "%s" $ROOTDIR/images/tmp/$ROOTFS.ext4)

do_populate_rootfs() {
	# add files to rootfs

	# kernel, dtb, modules
	echo "Copying kernel"
	cd $ROOTDIR/images/tmp/linux/
	for i in boot/Image-${KRELEASE} boot/config-${KRELEASE} `find boot/dtbs` `find usr/lib`; do
		if [ -d $i ]; then
			e2mkdir -G 0 -O 0 $ROOTDIR/images/tmp/$ROOTFS.ext4:$i
		fi
		if [ -f $i ]; then
			DIR=`dirname $i`
			e2cp -G 0 -O 0 -p $ROOTDIR/images/tmp/linux/$i $ROOTDIR/images/tmp/$ROOTFS.ext4:$DIR
		fi
	done

	# overlay
	cd $ROOTDIR/overlay/
	for i in `find *`; do
		if [ -d $i ]; then
			e2mkdir -G 0 -O 0 $ROOTDIR/images/tmp/$ROOTFS.ext4:$i
		fi
		if [ -f $i ]; then
			DIR=`dirname $i`
			e2cp -G 0 -O 0 -p $ROOTDIR/overlay/$i $ROOTDIR/images/tmp/$ROOTFS.ext4:$DIR
		fi
	done

	# check filesystem
	e2fsck -fy $ROOTDIR/images/tmp/$ROOTFS.ext4
}
do_populate_rootfs

#
# EFI Partition
#

rm -f $ROOTDIR/images/tmp/efi.part
truncate -s ${EFI_SIZE} $ROOTDIR/images/tmp/efi.part
mkfs.vfat -n ESP $ROOTDIR/images/tmp/efi.part
EFI_SIZE=$(stat -c "%s" $ROOTDIR/images/tmp/efi.part)

#
# Disk Image
#

function do_firstboot() {
	# execute stage3 post-image configuration script inside VM on full disk image
	qemu-system-aarch64 \
		-m 1G \
		-M virt \
		-cpu max,pauth-impdef=on,sve=on \
		-smp 4 \
		-device virtio-rng-device \
		-netdev user,id=eth0 \
		-device virtio-net-device,netdev=eth0 \
		-drive file=$ROOTDIR/images/snapdragon.img,if=none,format=raw,id=hd0,discard=unmap \
		-device virtio-blk-device,drive=hd0 \
		-nographic \
		-no-reboot \
		-kernel "${ROOTDIR}/images/tmp/linux/boot/Image-${KRELEASE}" \
		-append "earlycon console=ttyAMA0 root=/dev/vda2 rootfstype=ext4 ip=dhcp rw init=/stage3.sh"
	:

	# check filesystem
	e2fsck -fy $ROOTDIR/images/tmp/$ROOTFS.ext4
}

# assemble complete disk image
EFIPART_START=$((1024*1024*4))
EFIPART_END=$((EFIPART_START+EFI_SIZE-1))
ROOTPART_START=$((EFIPART_END+1))
ROOTPART_END=$((ROOTPART_START+ROOTFS_SIZE-1))
IMAGE_SIZE=$((ROOTPART_END+1+33*512)) # have extra 31 sectors for backup gpt at end
rm -f $ROOTDIR/images/snapdragon.img
truncate -s ${IMAGE_SIZE} $ROOTDIR/images/snapdragon.img

echo parted --script $ROOTDIR/images/snapdragon.img -- mklabel gpt mkpart esp fat32 ${EFIPART_START}B ${EFIPART_END}B mkpart primary ${ROOTPART_START}B ${ROOTPART_END}B
parted --script $ROOTDIR/images/snapdragon.img -- mklabel gpt mkpart esp fat32 ${EFIPART_START}B ${EFIPART_END}B mkpart primary ${ROOTPART_START}B ${ROOTPART_END}B
dd if=$ROOTDIR/images/tmp/$ROOTFS.ext4 of=$ROOTDIR/images/snapdragon.img bs=512 seek=$((ROOTPART_START/512)) conv=notrunc
dd if=$ROOTDIR/images/tmp/efi.part of=$ROOTDIR/images/snapdragon.img bs=512 seek=$((EFIPART_START/512)) conv=notrunc

do_firstboot
