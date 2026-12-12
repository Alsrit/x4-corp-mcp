MOD := x4-mod/x4corp
LUA := $(wildcard $(MOD)/ui/*.lua)
DEST ?= $(HOME)/Games/SteamLibrary/steamapps/common/X4 Foundations/extensions/x4corp
PYTEST ?= $(if $(wildcard mcp-server/.venv/bin/pytest),mcp-server/.venv/bin/pytest,pytest)

.PHONY: check-lua test deploy

check-lua:
	@set -e; for file in $(LUA); do luajit -bl "$$file" >/dev/null; done
	@echo "LuaJIT: $(words $(LUA)) files OK"

test: check-lua
	$(PYTEST) mcp-server/tests
	git diff --check

deploy: check-lua
	@test -f "$(DEST)/content.xml" || { echo "Missing installed x4corp extension: $(DEST)"; exit 1; }
	@set -e; for file in $(patsubst $(MOD)/%,%,$(LUA)) md/x4corp_md.xml; do \
		cmp -s "$(MOD)/$$file" "$(DEST)/$$file" || cp "$(MOD)/$$file" "$(DEST)/$$file"; \
		cmp "$(MOD)/$$file" "$(DEST)/$$file"; \
	done
	@echo "Verified Lua and MD files in $(DEST)"
