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
DafeiyuPetAI_FILES = DafeiyuPetAI.m
DafeiyuPetAI_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error
DafeiyuPetAI_FRAMEWORKS = Foundation UIKit
DafeiyuPetAI_LDFLAGS = -Wl,-undefined,dynamic_lookup
DafeiyuPetAI_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/tweak.mk

# 设置页：协议开关（写入 com.chenlin8023.dafeiyupetai / protocol）
BUNDLE_NAME = DafeiyuPetAIPrefs
DafeiyuPetAIPrefs_FILES = DafeiyuPetAIPrefs.mm
DafeiyuPetAIPrefs_INSTALL_PATH = /Library/PreferenceBundles
DafeiyuPetAIPrefs_FRAMEWORKS = UIKit
DafeiyuPetAIPrefs_PRIVATE_FRAMEWORKS = Preferences
DafeiyuPetAIPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error
# Preferences 是私有框架，链接器要显式给 -F 路径（否则 ld: framework 'Preferences' not found）
DafeiyuPetAIPrefs_LDFLAGS = -F$(shell xcrun --sdk iphoneos --show-sdk-path)/System/Library/PrivateFrameworks

include $(THEOS_MAKE_PATH)/bundle.mk

after-install::
	install.exec "killall -9 SpringBoard" || true
