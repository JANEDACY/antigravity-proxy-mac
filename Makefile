.PHONY: build test sync install clean

APP_NAME = AntigravityProxy.app
BUILD_APP = build/$(APP_NAME)

build:
	bash scripts/build.sh

test: build
	python3 scripts/test_e2e.py

sync: build
	./$(BUILD_APP)/Contents/MacOS/AntigravityProxy --sync-only

install: build
	rm -rf /Applications/$(APP_NAME)
	cp -R $(BUILD_APP) /Applications/$(APP_NAME)
	@echo "已安装到 /Applications/$(APP_NAME)"

clean:
	rm -rf build
