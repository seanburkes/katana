/* Embed the host-built read-only initramfs image in kernel rodata. The fixture
 * build runs before assembly compilation. */

.section .rodata.initramfs,"a",@progbits
.p2align 4
.global katana_initramfs_start
katana_initramfs_start:
.incbin "build/initramfs.img"
.global katana_initramfs_end
katana_initramfs_end:
