include $(TOPDIR)/rules.mk

# 预编译包（来自 Prism-RS-WZFX-2.0.0-r121.apk），保持与厂商 APK 相同的包名/版本，
# 后续升级只需替换 files/ 并同步 PKG_VERSION / PKG_RELEASE。
PKG_NAME:=pig
PKG_VERSION:=2.0.0
PKG_RELEASE:=121

PKG_LICENSE:=GPL-2.0
PKG_MAINTAINER:=WZFX

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk

define Package/pig
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Prism-RS (Prism Rs) prebuilt
  DEPENDS:=+curl +ca-bundle
endef

define Package/pig/description
  Prebuilt Prism-RS (WZFX) package: Concord/Mihomo routing core and
  LuCI "Prism Rs" management pages, repackaged from Prism-RS-WZFX apk.
endef

define Package/pig/conffiles
/etc/config/rs_selfproxy_detect
/etc/prism-rs/cn_ipv4.txt
/etc/prism-rs/cn_ipv6.txt
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)/rootfs
	$(CP) ./files/. $(PKG_BUILD_DIR)/rootfs/
endef

define Build/Compile
endef

# 安装阶段 cwd 就是 $(PKG_BUILD_DIR)，不能把 $(PKG_BUILD_DIR)/. 往它的子目录 $(1) 里拷
# （cp 会报 cannot copy a directory into itself），统一从 rootfs/ 子目录安装
define Package/pig/install
	$(CP) $(PKG_BUILD_DIR)/rootfs/. $(1)/
endef

$(eval $(call BuildPackage,pig))