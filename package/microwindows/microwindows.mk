MICROWINDOWS_VERSION = 77c9a3559098ab9516b1dd84b3307147e94e0486
MICROWINDOWS_SITE = https://github.com/ghaerr/microwindows.git
MICROWINDOWS_SITE_METHOD = git
MICROWINDOWS_INSTALL_STAGING = YES
MICROWINDOWS_DEPENDENCIES = zlib

define MICROWINDOWS_CONFIGURE_CMDS
	cp $(@D)/src/Configs/config.linux-fb $(@D)/src/config
	sed -i -E 's/^(HAVE_(JPEG|PNG|FREETYPE_2|TIFF|T1LIB|FRIBIDI)_SUPPORT)[[:space:]]*=.*/\1 = N/' \
		$(@D)/src/config
endef

define MICROWINDOWS_BUILD_CMDS
	$(TARGET_MAKE_ENV) $(MAKE) -C $(@D)/src \
		CC="$(TARGET_CC)" \
		CXX="$(TARGET_CXX)" \
		AR="$(TARGET_AR)" \
		RANLIB="$(TARGET_RANLIB)" \
		STRIP="$(TARGET_STRIP)" \
		NATIVETOOLSPREFIX="$(TARGET_CROSS)"
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) -I$(@D)/src/include \
		package/microwindows/gaspard-desktop.c \
		package/microwindows/gaspard-terminal.c \
		$(@D)/src/lib/libmwin.a $(@D)/src/lib/libmwimages.a \
		-lz -lm -lutil -o $(@D)/src/bin/gaspard-desktop
endef

define MICROWINDOWS_INSTALL_TARGET_CMDS
	$(INSTALL) -d $(TARGET_DIR)/usr/bin
	for bin in $(@D)/src/bin/*; do \
		case "$$(basename "$$bin")" in \
			makebmp|convpbm|convbmp|convbdf) continue ;; \
		esac; \
		if [ -f "$$bin" ] && [ -x "$$bin" ]; then \
			$(INSTALL) -m 0755 "$$bin" $(TARGET_DIR)/usr/bin/; \
		fi; \
	done
endef

define MICROWINDOWS_INSTALL_STAGING_CMDS
	$(INSTALL) -d $(STAGING_DIR)/usr/include/microwindows
	cp -a $(@D)/src/include/. \
		$(STAGING_DIR)/usr/include/microwindows/
	$(INSTALL) -d $(STAGING_DIR)/usr/lib
	cp -a $(@D)/src/lib/*.a $(STAGING_DIR)/usr/lib/
endef

$(eval $(generic-package))

# Rebuild the desktop when its local sources change in an existing output tree.
$(MICROWINDOWS_TARGET_BUILD): $(addprefix $(TOPDIR)/package/microwindows/, \
	gaspard-desktop.c gaspard-terminal.c gaspard-terminal.h microwindows.mk)
