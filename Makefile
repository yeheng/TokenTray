export MACOSX_DEPLOYMENT_TARGET = 13.0
PROFILE = debug
APP = target/$(if $(filter release,$(PROFILE)),release/)TokenTray.app
BIN = $(APP)/Contents/MacOS/TokenTray
OPT = $(if $(filter release,$(PROFILE)),-O -whole-module-optimization)

.PHONY: app run test release dmg notarize
app:
	cargo build --locked $(if $(filter release,$(PROFILE)),--release)
	mkdir -p $(APP)/Contents/MacOS
	cp macos/Info.plist $(APP)/Contents/
	swiftc $(OPT) -target $$(uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) -module-cache-path target/swift-cache \
		-import-objc-header macos/TokenTray.h macos/*.swift target/$(PROFILE)/libtokentray.a \
		-lsqlite3 -framework Security -framework SystemConfiguration -framework WebKit -o $(BIN)
	codesign --force --sign - $(if $(OPT),--options runtime) $(APP)
	codesign --verify --strict $(APP)

run: app
	open $(APP)

test: app
	cargo test --locked $(if $(filter release,$(PROFILE)),--release)
	$(BIN) --check fixtures/snapshot.json fixtures/token-usage.json

release:
	$(MAKE) PROFILE=release test

dmg: release
	sh scripts/package-macos.sh local

notarize: release
	sh scripts/package-macos.sh notarize
