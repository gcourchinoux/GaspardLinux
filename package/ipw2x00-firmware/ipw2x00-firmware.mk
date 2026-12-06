################################################################################
#
# ipw2x00-firmware
#
################################################################################

IPW2X00_FIRMWARE_VERSION = 20230210-5
IPW2X00_FIRMWARE_SOURCE = firmware-ipw2x00_$(IPW2X00_FIRMWARE_VERSION)_all.deb
IPW2X00_FIRMWARE_SITE = https://deb.debian.org/debian/pool/non-free-firmware/f/firmware-nonfree
IPW2X00_FIRMWARE_LICENSE = Intel proprietary firmware license
IPW2X00_FIRMWARE_LICENSE_FILES = usr/share/doc/firmware-ipw2x00/copyright

define IPW2X00_FIRMWARE_EXTRACT_CMDS
	ar p $(IPW2X00_FIRMWARE_DL_DIR)/$(IPW2X00_FIRMWARE_SOURCE) data.tar.xz | \
		$(TAR) -xJf - -C $(@D)
endef

define IPW2X00_FIRMWARE_INSTALL_TARGET_CMDS
	$(INSTALL) -d $(TARGET_DIR)/lib/firmware
	$(INSTALL) -m 0644 $(@D)/lib/firmware/ipw*.fw $(TARGET_DIR)/lib/firmware/
	$(INSTALL) -m 0644 $(@D)/$(IPW2X00_FIRMWARE_LICENSE_FILES) \
		$(TARGET_DIR)/lib/firmware/ipw2x00.LICENSE
endef

$(eval $(generic-package))
