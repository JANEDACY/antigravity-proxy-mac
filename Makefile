.PHONY: build test sync install build-plugin install-plugin clean

export PATH := $(HOME)/.hermes/node/bin:/opt/homebrew/bin:/usr/local/bin:$(PATH)

APP_NAME = AntigravityProxy.app
BUILD_APP = build/$(APP_NAME)
PLUGIN_NAME = antigravity-proxy
PLUGIN_DIR = $(HOME)/.gemini/config/plugins/$(PLUGIN_NAME)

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

build-plugin:
	@if [ ! -d plugin/node_modules ]; then \
		cd plugin && npm install --no-audit --no-fund; \
	fi
	cd plugin && npm run build

install-plugin: build-plugin
	mkdir -p "$(PLUGIN_DIR)"
	rm -rf "$(PLUGIN_DIR)/assets" "$(PLUGIN_DIR)/dist" "$(PLUGIN_DIR)/skills" "$(PLUGIN_DIR)/src" "$(PLUGIN_DIR)/node_modules"
	cp plugin/plugin.json plugin/mcp_config.json plugin/package.json "$(PLUGIN_DIR)/"
	cp -R plugin/assets plugin/dist plugin/skills plugin/src plugin/node_modules "$(PLUGIN_DIR)/"
	@echo "已安装内嵌插件到 $(PLUGIN_DIR)"

clean:
	rm -rf build plugin/dist
