################################################################################
#
# b43-firmware
#
################################################################################

B43_FIRMWARE_SITE = https://downloads.openwrt.org/sources

ifeq ($(BR2_PACKAGE_B43_FIRMWARE_KERNEL_AFTER_3_2),y)
B43_FIRMWARE_VERSION = 5.100.138
B43_FIRMWARE_SOURCE = broadcom-wl-$(B43_FIRMWARE_VERSION).tar.bz2
B43_FIRMWARE_DRIVER_FILE = linux/wl_apsta.o
else ifeq ($(BR2_PACKAGE_B43_FIRMWARE_KERNEL_BEFORE_3_2),y)
B43_FIRMWARE_VERSION = 5.10.56.27.3
B43_FIRMWARE_SOURCE = broadcom-wl-$(B43_FIRMWARE_VERSION)_mipsel.tar.bz2
B43_FIRMWARE_DRIVER_FILE = driver/wl_apsta/wl_prebuilt.o
endif

B43_FIRMWARE_LICENSE = PROPRIETARY
B43_FIRMWARE_REDISTRIBUTE = NO

B43_FIRMWARE_DEPENDENCIES = host-b43-fwcutter

ifeq ($(BR2_PACKAGE_B43_FIRMWARE_LEGACY),y)
B43_FIRMWARE_LEGACY_SOURCE = wl_apsta-3.130.20.0.o
B43_FIRMWARE_EXTRA_DOWNLOADS += $(B43_FIRMWARE_LEGACY_SOURCE)
define B43_FIRMWARE_INSTALL_LEGACY
	$(HOST_DIR)/bin/b43-fwcutter -w $(TARGET_DIR)/lib/firmware/ \
		$(B43_FIRMWARE_DL_DIR)/$(B43_FIRMWARE_LEGACY_SOURCE)
endef
endif

define B43_FIRMWARE_INSTALL_TARGET_CMDS
	$(INSTALL) -d -m 0755 $(TARGET_DIR)/lib/firmware/
	$(HOST_DIR)/bin/b43-fwcutter -w $(TARGET_DIR)/lib/firmware/ $(@D)/$(B43_FIRMWARE_DRIVER_FILE)
	$(B43_FIRMWARE_INSTALL_LEGACY)
endef

$(eval $(generic-package))
