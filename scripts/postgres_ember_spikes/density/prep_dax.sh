#!/bin/bash
# Experiment only: make a DAX-bootable copy of the ember root image. Adds
# the persistent memory drivers to the guest, extracts its kernel and
# initramfs for direct boot, and keeps only the root filesystem, padded to
# 2 MiB, since DAX refuses a partition that is not 2 MiB aligned.
set -e
SRC=/var/storage/images/postgres-cell-root-18-20260925.1.0.raw
DST=/var/storage/images/postgres-cell-root-18-dax.raw
K=6.8.0-139-generic
cp --sparse=always $SRC $DST.full
L=$(losetup -fP --show $DST.full)
M=/mnt/dax; mkdir -p $M
mount ${L}p1 $M; mount ${L}p16 $M/boot
for d in dev proc sys; do mount --bind /$d $M/$d; done
mv $M/etc/resolv.conf $M/etc/resolv.conf.dax-orig; cp /etc/resolv.conf $M/etc/resolv.conf
chroot $M apt-get -qq update
DEBIAN_FRONTEND=noninteractive chroot $M apt-get -qq install -y linux-modules-extra-$K
printf "virtio_pmem\nnd_pmem\ndax_pmem\n" >> $M/etc/initramfs-tools/modules
chroot $M update-initramfs -u -k $K
cp $M/boot/vmlinuz-$K /var/storage/images/dax-vmlinuz; cp $M/boot/initrd.img-$K /var/storage/images/dax-initrd
chmod 644 /var/storage/images/dax-vmlinuz /var/storage/images/dax-initrd
sed -i -E "/[[:space:]]\/boot(\/efi)?[[:space:]]/s/^/# dax: /" $M/etc/fstab
rm $M/etc/resolv.conf; mv $M/etc/resolv.conf.dax-orig $M/etc/resolv.conf
chroot $M apt-get -qq clean
umount -R $M
dd if=${L}p1 of=$DST bs=4M conv=sparse status=none
losetup -d $L; rm $DST.full
truncate -s $(( ($(stat -c %s $DST) + 2097151) / 2097152 * 2097152 )) $DST
