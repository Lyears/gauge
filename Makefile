VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
SEMVER  := $(or $(shell printf '%s' '$(VERSION)' | sed -nE 's/^v?([0-9]+(\.[0-9]+)*).*/\1/p'), 0.0.0)
BUILDNUM := $(or $(shell git rev-list --count HEAD 2>/dev/null), 1)

IDENTITY_FILE ?= $(HOME)/.config/macos-codesign/identity
SIGN_IDENTITY ?= $(if $(MACOS_SIGN_IDENTITY),$(MACOS_SIGN_IDENTITY),$(if $(APPLE_SIGNING_IDENTITY),$(APPLE_SIGNING_IDENTITY),$(shell sed -n '1p' $(IDENTITY_FILE) 2>/dev/null | sed 's/\r$$//')))
SIGN_IDENTITY := $(if $(strip $(SIGN_IDENTITY)),$(strip $(SIGN_IDENTITY)),-)

SWIFT_RELEASE_FLAGS := -c release -Xswiftc -Osize -Xswiftc -warnings-as-errors
ARCHS     ?= $(shell uname -m)
UNIVERSAL ?= 0
DIST      := build/dist
APP       := build/bin/Gauge.app
APPICON   := build/icon/AppIcon.icns
DMGROOT   := build/dmg
ifeq ($(UNIVERSAL),1)
APP_TARGET := app-universal
ARCH_TAG   := universal
else
APP_TARGET := app
ARCH_TAG   := $(ARCHS)
endif
APKZIP    := $(DIST)/Gauge-$(SEMVER)-macos-$(ARCH_TAG).zip
APKDMG    := $(DIST)/Gauge-$(SEMVER)-macos-$(ARCH_TAG).dmg

.PHONY: test build icons app app-universal run-app dmg dist clean version-check

CLT_TESTING_MACRO := /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib
TEST_PLUGIN_FLAGS := $(if $(wildcard $(CLT_TESTING_MACRO)),-Xswiftc -load-plugin-library -Xswiftc $(CLT_TESTING_MACRO),)

test:
	swift test --scratch-path .build/test -Xswiftc -warnings-as-errors $(TEST_PLUGIN_FLAGS)

build:
	swift build $(SWIFT_RELEASE_FLAGS)

$(APPICON):
	python3 scripts/make_icons.py

icons:
	python3 scripts/make_icons.py

app: $(APPICON)
	@mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	swift build --scratch-path .build/release-$(ARCHS) $(SWIFT_RELEASE_FLAGS) --arch $(ARCHS)
	@BIN_DIR="$$(swift build --scratch-path .build/release-$(ARCHS) $(SWIFT_RELEASE_FLAGS) --arch $(ARCHS) --show-bin-path)"; \
	cp "$$BIN_DIR/Gauge" "$(APP)/Contents/MacOS/Gauge"
	@strip -x "$(APP)/Contents/MacOS/Gauge"
	@cp packaging/Info.plist "$(APP)/Contents/Info.plist"
	@/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(SEMVER)" \
		-c "Set :CFBundleVersion $(BUILDNUM)" \
		-c "Set :CFBundleIdentifier com.abcdlsj.gauge" "$(APP)/Contents/Info.plist"
	@cp $(APPICON) "$(APP)/Contents/Resources/AppIcon.icns"
	@codesign --force --deep --sign "$(SIGN_IDENTITY)" "$(APP)"
	@echo "signed $(APP) with $(if $(filter -,$(SIGN_IDENTITY)),ad-hoc,$(SIGN_IDENTITY))"
	@echo "built $(APP) $(SEMVER) ($(BUILDNUM)) $$(lipo -archs "$(APP)/Contents/MacOS/Gauge") ($$(du -sh "$(APP)/Contents/MacOS/Gauge" | cut -f1))"

app-universal: $(APPICON)
	@mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	swift build --scratch-path .build/release-arm64 $(SWIFT_RELEASE_FLAGS) --arch arm64
	swift build --scratch-path .build/release-x86_64 $(SWIFT_RELEASE_FLAGS) --arch x86_64
	@ARM_DIR="$$(swift build --scratch-path .build/release-arm64 $(SWIFT_RELEASE_FLAGS) --arch arm64 --show-bin-path)"; \
	X86_DIR="$$(swift build --scratch-path .build/release-x86_64 $(SWIFT_RELEASE_FLAGS) --arch x86_64 --show-bin-path)"; \
	lipo -create -output "$(APP)/Contents/MacOS/Gauge" "$$ARM_DIR/Gauge" "$$X86_DIR/Gauge"
	@strip -x "$(APP)/Contents/MacOS/Gauge"
	@cp packaging/Info.plist "$(APP)/Contents/Info.plist"
	@/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(SEMVER)" \
		-c "Set :CFBundleVersion $(BUILDNUM)" \
		-c "Set :CFBundleIdentifier com.abcdlsj.gauge" "$(APP)/Contents/Info.plist"
	@cp $(APPICON) "$(APP)/Contents/Resources/AppIcon.icns"
	@codesign --force --deep --sign "$(SIGN_IDENTITY)" "$(APP)"
	@echo "signed $(APP) with $(if $(filter -,$(SIGN_IDENTITY)),ad-hoc,$(SIGN_IDENTITY))"
	@echo "built universal $(APP) $(SEMVER) ($(BUILDNUM)) $$(lipo -archs "$(APP)/Contents/MacOS/Gauge") ($$(du -sh "$(APP)/Contents/MacOS/Gauge" | cut -f1))"

run-app: app
	open "$(APP)"

dmg: $(APP_TARGET)
	@mkdir -p "$(DIST)"
	@rm -rf "$(DMGROOT)"
	@mkdir -p "$(DMGROOT)"
	@ditto "$(APP)" "$(DMGROOT)/Gauge.app"
	@ln -s /Applications "$(DMGROOT)/Applications"
	@rm -f "$(APKDMG)"
	@hdiutil create -quiet -volname "Gauge $(SEMVER)" -srcfolder "$(DMGROOT)" \
		-fs HFS+ -format UDZO -ov "$(APKDMG)"
	@rm -rf "$(DMGROOT)"
	@echo "built $(APKDMG) ($$(du -h "$(APKDMG)" | cut -f1))"

dist: dmg
	@mkdir -p "$(DIST)"
	@rm -f "$(APKZIP)"
	@ditto -c -k --keepParent "$(APP)" "$(APKZIP)"
	@echo "built $(APKZIP)"

version-check:
	@v=$(SEMVER); \
	grep -q "CFBundleShortVersionString</key><string>$$v</string>" packaging/Info.plist || \
		{ echo "packaging/Info.plist is not $$v"; exit 1; }; \
	echo "version $$v is consistent"

clean:
	rm -rf .build build/dist build/dmg build/bin
