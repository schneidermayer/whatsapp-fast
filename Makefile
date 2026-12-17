APP := .build/whatsapp-fast.app
.PHONY: app test install demo bridge

test:
	./scripts/test-version.sh
	cd bridge && WA_TEST_QR=0 go test ./... && go vet ./...
	swift test

bridge:
	mkdir -p .build
	cd bridge && CGO_ENABLED=1 CGO_CFLAGS="-O2 -mmacosx-version-min=14.0" CGO_LDFLAGS="-mmacosx-version-min=14.0" MACOSX_DEPLOYMENT_TARGET=14.0 go build -trimpath -ldflags="-s -w" -o ../.build/wa-bridge .

.build/AppIcon.icns: macos/AppIcon.svg
	mkdir -p .build/AppIcon.iconset
	@set -e; for s in 16 32 128 256 512; do \
		base=.build/AppIcon.iconset/icon_$${s}x$$s; \
		sips -s format png -z $$s $$s $< --out "$$base.png" >/dev/null; \
		t=$$((s*2)); sips -s format png -z $$t $$t $< --out "$$base@2x.png" >/dev/null; \
	done
	iconutil -c icns .build/AppIcon.iconset -o $@

app: bridge .build/AppIcon.icns
	swift build -c release
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp .build/release/whatsapp-fast .build/wa-bridge $(APP)/Contents/MacOS/
	cp macos/Info.plist $(APP)/Contents/
	plutil -replace CFBundleShortVersionString -string "$$(scripts/version.sh)" $(APP)/Contents/Info.plist
	plutil -replace CFBundleVersion -string "$$(git rev-list --count HEAD 2>/dev/null || echo 0)" $(APP)/Contents/Info.plist
	cp .build/AppIcon.icns $(APP)/Contents/Resources/
	codesign -fs - $(APP)/Contents/MacOS/wa-bridge
	codesign -fs - $(APP)
	codesign --verify --deep --strict $(APP)

demo:
	swift run whatsapp-fast --demo

install: app
	./scripts/install.sh

.PHONY: ui-test e2e-test
ui-test: app
	swift scripts/NativeUI.swift ui $(CASE)

e2e-test: app
	./scripts/e2e.sh $(CASE)

.PHONY: benchmark
benchmark:
	mkdir -p .build
	swiftc -O Sources/WhatsAppFast/Protocol.swift Sources/WhatsAppFast/Database.swift scripts/Benchmark.swift -o .build/benchmark
	.build/benchmark
