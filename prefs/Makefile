# Debug builds only: Settings > NativeAOD with Export logs (share sheet) and Clear logs.
TARGET = iphone:clang:16.5:16.0
ARCHS ?= arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = NativeAODPrefs
NativeAODPrefs_FILES = NAPRootListController.m
NativeAODPrefs_FRAMEWORKS = UIKit
NativeAODPrefs_PRIVATE_FRAMEWORKS = Preferences
NativeAODPrefs_INSTALL_PATH = /Library/PreferenceBundles
NativeAODPrefs_CFLAGS = -fobjc-arc -DNATIVEAOD_VERSION='"$(NATIVEAOD_VERSION)"'

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/NativeAOD.plist"$(ECHO_END)
