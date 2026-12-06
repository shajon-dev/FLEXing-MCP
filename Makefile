ifeq ($(SIMULATOR),1)
	export ARCHS = arm64 x86_64
	export TARGET = simulator:clang::15.0
	# Theos signs simulator builds with 'Apple Development'. Without that
	# identity in the keychain the build dies at the signing step, after
	# compiling and linking fine; ad-hoc is all the simulator needs.
	export TARGET_CODESIGN_FLAGS ?= --sign -
else
	export THEOS_PACKAGE_SCHEME = rootless
	export ARCHS = arm64 arm64e
	export TARGET = iphone:latest:15.0
endif
INSTALL_TARGET_PROCESSES = SpringBoard
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FLEXing
$(TWEAK_NAME)_GENERATOR = internal
$(TWEAK_NAME)_FILES = Tweak.xm SpringBoard.xm
$(TWEAK_NAME)_CFLAGS += -fobjc-arc -w

include $(THEOS_MAKE_PATH)/tweak.mk

before-stage::
	find . -name ".DS_Store" -delete

# For printing variables from the makefile
print-%  : ; @echo $* = $($*)

# The SUBPROJECTS feature bundles both projects into
# one package. We want two separate packages.

SUBPROJECTS += libflex
include $(THEOS_MAKE_PATH)/aggregate.mk

# --- the MCP side -----------------------------------------------------------
# libFLEX.dylib carries FLEXBridge; mcp/ is the MCP server that drives it.
# build.py builds both and registers the server with the Claude clients. ARGS
# passes through, e.g. `make verify ARGS="-u <UDID>"`.

.PHONY: mcp mcp-test verify sim

mcp:
	cd mcp && uv sync

mcp-test:
	cd mcp && uv run pytest

verify:
	./build.py --verify-only $(ARGS)

# The simulator needs no signing: inject straight into a running app.
sim:
	$(MAKE) SIMULATOR=1

# --- editor support ---------------------------------------------------------
# clangd reads .clangd from the repository root. It is generated rather than
# committed: every path in it is absolute to whoever's theos install wrote it.
# There is no compile_commands.json, so clangd falls back to these flags for
# every file it opens, which is what the hand-edited sources need.
# shortcut: .xm files get plain Objective-C flags, so clangd still complains
# about the %hook directives logos.pl rewrites before the compiler sees them;
# generate real commands with `bear -- make` if that ever outweighs the cost of
# a full rebuild of FLEX.

.PHONY: compile-commands
compile-commands:
	@sdk=$$(ls -d "$(THEOS)"/sdks/iPhoneOS*.sdk 2>/dev/null | sort -V | tail -1); \
	[ -n "$$sdk" ] || { echo "error: no iPhoneOS SDK under $(THEOS)/sdks"; exit 1; }; \
	ver=$$(basename "$$sdk" .sdk | sed 's/^iPhoneOS//'); \
	{ \
	  echo "CompileFlags:"; \
	  echo "  Add:"; \
	  echo "    - -target"; \
	  echo "    - arm64-apple-ios$$ver"; \
	  echo "    - -isysroot"; \
	  echo "    - $$sdk"; \
	  echo "    - -I$(THEOS)/include"; \
	  echo "    - -I$(THEOS)/include/iphone"; \
	  echo "    - -I$(THEOS)/vendor/include"; \
	  echo "    - -I$(THEOS)/include/_fallback"; \
	  echo "    - -F$$sdk/System/Library/Frameworks"; \
	  echo "    - -F$$sdk/System/Library/PrivateFrameworks"; \
	  echo "    - -F$(THEOS)/vendor/lib"; \
	  echo "    - -I$$(pwd)"; \
	  echo "    - -I$$(pwd)/libflex"; \
	  find libflex/FLEX/Classes -type d | sort | sed "s|^|    - -I$$(pwd)/|"; \
	  echo "    - -fobjc-arc"; \
	  echo "    - -Wno-deprecated-declarations"; \
	  echo "    - -ferror-limit=0"; \
	  echo ""; \
	  echo "Diagnostics:"; \
	  echo "  Suppress:"; \
	  for d in unknown_type_name undeclared_var_use undeclared_var_use_suggest \
	           duplicate_decl_context expected_unqualified_id \
	           err_expected_unqualified expected_either expected_expression \
	           missing_method_context invalid_token_after_toplevel_declarator \
	           fatal_too_many_errors; do echo "    - $$d"; done; \
	  echo ""; \
	  echo "---"; \
	  echo "# Logos extensions are unknown to clangd, and an unknown extension"; \
	  echo "# yields no compiler job at all: \"expected exactly one compiler job\"."; \
	  echo "# Naming the language is what makes these open as source rather than"; \
	  echo "# failing. %hook still reads as an error, which is expected."; \
	  echo "If:"; \
	  echo "  PathMatch: .*\\.(xm|x|xi)"; \
	  echo "CompileFlags:"; \
	  echo "  Add: [-xobjective-c]"; \
	  echo "---"; \
	  echo "If:"; \
	  echo "  PathMatch: .*\\.xmi"; \
	  echo "CompileFlags:"; \
	  echo "  Add: [-xobjective-c++]"; \
	} > .clangd
	@echo "wrote .clangd"
