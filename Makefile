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
DafeiyuPetAI_FILES = DafeiyuPetAI.xm
DafeiyuPetAI_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error
DafeiyuPetAI_FRAMEWORKS = Foundation UIKit
DafeiyuPetAI_LDFLAGS = -Wl,-undefined,dynamic_lookup
DafeiyuPetAI_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard" || true
