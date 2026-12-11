# DafeiyuPetAI — com.minis.dafeiyupet 多协议 AI 增强（companion hook）
#
# 给 Minis 大肥鱼桌宠加：多供应商协议（chat-completions / responses）→ 图片输入 → 气泡多选项按钮。
#
# 只出 arm64e（SpringBoard 是 arm64e 进程），走仓库 CI（Apple 官方工具链）。

export ARCHS = arm64e
export TARGET = iphone:clang:latest:16.0
export INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = DafeiyuPetAI
DafeiyuPetAI_FILES = DafeiyuPetAI.m \
                     Reconstructed/DFYAI.m \
                     Reconstructed/DFYBubbleView.m \
                     Reconstructed/DPYOptionBubbleView.m
DafeiyuPetAI_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error
DafeiyuPetAI_FRAMEWORKS = Foundation UIKit
DafeiyuPetAI_LDFLAGS = -Wl,-undefined,dynamic_lookup
DafeiyuPetAI_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/tweak.mk

# 设置页：协议开关（写入 com.chenlin8023.dafeiyupetai / protocol）
# 注意：Xcode16 的 iPhoneOS SDK 已移除 PrivateFrameworks（无 Preferences.framework 二进制），
# 故不 link -framework Preferences，改用 -undefined,dynamic_lookup 让 PSListController 运行期从
# Preferences.app 解析；头文件来自 Theos 自带 vendor include。
BUNDLE_NAME = DafeiyuPetAIPrefs
DafeiyuPetAIPrefs_FILES = DafeiyuPetAIPrefs.mm
DafeiyuPetAIPrefs_INSTALL_PATH = /Library/PreferenceBundles
DafeiyuPetAIPrefs_FRAMEWORKS = UIKit
DafeiyuPetAIPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error -I$(THEOS)/vendor/include
DafeiyuPetAIPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk

# 维护脚本：Theos 不自动收根目录 postinst，打包前手动注入 DEBIAN
after-stage::
	mkdir -p $(THEOS_STAGING_DIR)/DEBIAN
	cp postinst $(THEOS_STAGING_DIR)/DEBIAN/postinst
	chmod 0755 $(THEOS_STAGING_DIR)/DEBIAN/postinst

after-install::
	install.exec "killall -9 SpringBoard" || true
	install.exec "killall -9 Preferences" || true
