# Simbr — developer convenience targets.
SHELL := /bin/bash
ROOT  := $(shell pwd)

.PHONY: help lint test install agent-bundle clean
help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*## "}{printf "  %-14s %s\n",$$1,$$2}'

lint: ## Syntax-check all shell + python
	@set -e; \
	for f in bin/simbr lib/*.sh mac-agent/agent-gate mac-agent/install-mac-agent.sh clients/android_window.sh install/get.sh tests/test-*.sh tests/fake-mac/*; do \
	  bash -n "$$f" && echo "ok  $$f"; done; \
	for f in lib/cfg.py mac-agent/exec-agent mac-agent/mb-input bench/glass_to_glass.py; do \
	  python3 -m py_compile "$$f" && echo "ok  $$f"; done

test: ## Run the regression test suite (no Mac needed; sync tests need mutagen + flock)
	@set -e; for t in tests/test-*.sh; do echo "== $$t"; bash "$$t"; done

install: ## Symlink `simbr` onto PATH (~/.local/bin)
	@mkdir -p $$HOME/.local/bin && ln -sf $(ROOT)/bin/simbr $$HOME/.local/bin/simbr && \
	  echo "linked simbr -> ~/.local/bin/simbr"

agent-bundle: ## Make a tarball of the Mac agent to copy to the Mac
	tar --exclude='__pycache__' --exclude='*.pyc' -czf simbr-mac-agent.tgz -C mac-agent . && echo "wrote simbr-mac-agent.tgz (copy to the Mac, extract, run install-mac-agent.sh)"

clean: ## Remove build artifacts
	rm -f simbr-mac-agent.tgz; find . -name '__pycache__' -type d -prune -exec rm -rf {} +
