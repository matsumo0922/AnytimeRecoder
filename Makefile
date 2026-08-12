#!/usr/bin/make -f

.PHONY: detekt generate

XCODE_PROJECT := iosApp/AnytimeRecoder.xcodeproj
KMP_CONFIGURATION ?= Debug

ifeq ($(KMP_CONFIGURATION),Debug)
KMP_XCFRAMEWORK_VARIANT := debug
else ifeq ($(KMP_CONFIGURATION),Release)
KMP_XCFRAMEWORK_VARIANT := release
else
$(error KMP_CONFIGURATION must be Debug or Release)
endif

detekt:
	./gradlew detekt --auto-correct --continue

generate:
	@printf '==> Building KMP XCFramework\n'
	@./gradlew :shared:assembleShared$(KMP_CONFIGURATION)XCFramework --no-daemon --no-configuration-cache
	@ln -sfn "$(KMP_XCFRAMEWORK_VARIANT)" shared/build/XCFrameworks/current
	@printf '==> Generating Xcode project\n'
	@xcodegen generate --spec iosApp/project.yml
	@printf '==> Generated %s\n' "$(XCODE_PROJECT)"
