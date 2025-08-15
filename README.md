# ARM64 Snapdragon Laptop Linux Kernel Development Scripts

This poroject aims to easily generate a bootable disk image complete with kernel and rootfs for use on aarch64 based devices.
It compiles the Linux kernel from source and injects it into a debian based rootfs.

The kernel sources can be changed from within `build/linux` directory, and upon rerunning the project script a new disk image is generated including those changes for quick testing with e.g. a usb flash drive.
Kernel configuration is changed via `configs/linux_additions.config` on top of the in-tree arm64 defconfig.

Currently a single devices is hard-coded in the `runme.sh` script -  the Microsoft Surface Pro 9 5G.

## Usage

```
# first-time setup
mkdir build
git clone https://kernel.googlesource.com/pub/scm/linux/kernel/git/torvalds/linux.git -b v6.16
docker build -t snapdragon_build docker

# (re-)generate image
docker run --rm -i -t -v "$PWD":/work snapdragon_build -u $(id -u) -g $(id -g)

sudo dd if=images/tmp/snapdragon.img bs=4M of=/dev/sdX
```
