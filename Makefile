NAME := Petal
SCHEME := Petal
PLATFORMS := iphoneos maccatalyst

TMPDIR ?= /tmp
TMP := $(patsubst %/,%,$(TMPDIR))/$(NAME)
CERT_JSON_URL := https://backloop.dev/pack.json
APP_BUNDLE := _build/Payload/$(NAME).app
RESOURCE_DIR := .

.PHONY: all clean deps $(PLATFORMS)

all: $(PLATFORMS)

clean:
	rm -rf "$(TMP)"
	rm -rf packages
	rm -rf Payload

deps:
	rm -rf deps || true
	mkdir -p deps

	curl -fsSL "$(CERT_JSON_URL)" -o cert.json
	jq -r '.cert' cert.json > deps/server.crt
	jq -r '.key1, .key2' cert.json > deps/server.pem
	jq -r '.info.domains.commonName' cert.json > deps/commonName.txt

maccatalyst: RESOURCE_DIR := Contents/Resources

$(PLATFORMS): deps
	rm -rf _build

	@if [ "$@" = "iphoneos" ]; then \
		DEST="generic/platform=iOS"; \
	else \
		DEST="generic/platform=macOS,variant=Mac Catalyst"; \
	fi; \
	xcodebuild \
		-project Feather.xcodeproj \
		-scheme $(SCHEME) \
		-configuration Release \
		-destination "$$DEST" \
		-derivedDataPath "$(TMP)/$@" \
		-skipPackagePluginValidation \
		CODE_SIGNING_ALLOWED=NO \
		ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES=NO

	mkdir -p _build/Payload
	cp -R _build/Applications/*.app "$(APP_BUNDLE)"
	chmod -R 0755 "$(APP_BUNDLE)"
	mkdir -p "$(APP_BUNDLE)/$(RESOURCE_DIR)"
	cp deps/* "$(APP_BUNDLE)/$(RESOURCE_DIR)/"
	codesign --force --sign - --timestamp=none "$(APP_BUNDLE)"

	mkdir -p packages

	@if [ "$@" = "iphoneos" ]; then \
		ditto -c -k --sequesterRsrc --keepParent _build/Payload "packages/$(NAME).ipa"; \
	else \
		ditto -c -k --sequesterRsrc --keepParent "$(APP_BUNDLE)" "packages/$(NAME)_Catalyst.zip"; \
	fi
