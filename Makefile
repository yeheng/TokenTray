export MACOSX_DEPLOYMENT_TARGET = 13.0
.DEFAULT_GOAL = app
PROFILE = debug
APP = target/$(if $(filter release,$(PROFILE)),release/)TokenTray.app
BIN = $(APP)/Contents/MacOS/TokenTray
OPT = $(if $(filter release,$(PROFILE)),-O -whole-module-optimization)

.PHONY: app web-assets run test test-web release dmg notarize
web/node_modules/.package-lock.json: web/package.json web/package-lock.json
	cd web && npm ci --prefer-offline --no-audit --no-fund

web-assets: web/node_modules/.package-lock.json
	cd web && npm run build

test-web: web-assets
	cd web && npm test

app: web-assets
	cargo build --features desktop --locked $(if $(filter release,$(PROFILE)),--release)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp macos/Info.plist $(APP)/Contents/
	cp icons/TokenTray.icns $(APP)/Contents/Resources/
	swiftc $(OPT) -target $$(uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) -module-cache-path target/swift-cache \
		-import-objc-header macos/TokenTray.h macos/*.swift target/$(PROFILE)/libtokentray.a \
		-lsqlite3 -framework Security -framework SystemConfiguration -framework ApplicationServices -framework Carbon -framework CoreVideo -liconv -o $(BIN)
	codesign --force --sign - $(if $(OPT),--options runtime) $(APP)
	codesign --verify --strict $(APP)

run: app
	open $(APP)

test: app
	cargo test --workspace --features desktop --locked $(if $(filter release,$(PROFILE)),--release)
	$(BIN) --check fixtures/snapshot.json fixtures/token-usage.json

release:
	$(MAKE) PROFILE=release test

dmg: release
	sh scripts/package-macos.sh local

notarize: release
	sh scripts/package-macos.sh notarize
