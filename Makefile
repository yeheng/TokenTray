export MACOSX_DEPLOYMENT_TARGET = 13.0
APP = target/TokenTray.app
BIN = $(APP)/Contents/MacOS/TokenTray

.PHONY: app run test
app:
	cargo build --locked
	mkdir -p $(APP)/Contents/MacOS
	cp macos/Info.plist $(APP)/Contents/
	swiftc -target $$(uname -m)-apple-macosx13.0 -module-cache-path target/swift-cache \
		-import-objc-header macos/TokenTray.h macos/*.swift target/debug/libtokentray.a \
		-lsqlite3 -framework Security -framework SystemConfiguration -framework WebKit -o $(BIN)
	codesign --force --sign - $(APP)

run: app
	open $(APP)

test: app
	cargo test --locked
	$(BIN) --check fixtures/snapshot.json fixtures/token-usage.json
