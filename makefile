# recipes use bash for pipefail support (ubuntu's default sh is dash)
SHELL := /bin/bash

.DEFAULT_GOAL := help

IMAGE?=zfs-sleep-pool-when-idle
GIT_COMMIT?=$(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
# falls back to dev when there is no tag yet (the || must wrap git, not sed, or it never fires)
GIT_VERSION?=$(shell (git describe --tags --dirty 2>/dev/null || echo dev) | sed 's/-\([0-9]*\)-g/+\1@g/')

# dev tools live in .tools/bin (gitignored) at the versions pinned here, the single source of truth for make and CI: shellcheck, typos and zizmor
# are static binaries from their github releases, yamllint is pip installed into a repo-local venv, markdownlint-cli2 is npm installed into a
# repo-local prefix, and actionlint is built with go from katbyte/actionlint, the fork the other repos use. all rebuild when this makefile changes.
TOOLS_BIN?=.tools/bin
ACTIONLINT_VERSION=v1.7.13
MARKDOWNLINT_CLI2_VERSION=0.23.2
SHELLCHECK_VERSION=v0.11.0
TYPOS_VERSION=v1.50.1
YAMLLINT_VERSION=1.38.0
ZIZMOR_VERSION=v1.30.1
ACTIONLINT=$(TOOLS_BIN)/actionlint
MARKDOWNLINT=$(TOOLS_BIN)/markdownlint-cli2
SHELLCHECK=$(TOOLS_BIN)/shellcheck
TYPOS=$(TOOLS_BIN)/typos
YAMLLINT=$(TOOLS_BIN)/yamllint
ZIZMOR=$(TOOLS_BIN)/zizmor

$(ACTIONLINT): makefile
	@command -v go >/dev/null || (echo "go is required to build actionlint" && exit 1)
	@echo "==> building actionlint $(ACTIONLINT_VERSION)..."
	@mkdir -p $(TOOLS_BIN)
	@GOBIN=$(abspath $(TOOLS_BIN)) GOFLAGS=-mod=mod go install github.com/katbyte/actionlint/cmd/actionlint@$(ACTIONLINT_VERSION)

$(SHELLCHECK): makefile
	@echo "==> downloading shellcheck $(SHELLCHECK_VERSION)..."
	@mkdir -p $(TOOLS_BIN)
	@os=$$(uname | tr 'A-Z' 'a-z'); arch=$$(uname -m); [ "$$arch" = "arm64" ] && arch=aarch64; curl -sSfL "https://github.com/koalaman/shellcheck/releases/download/$(SHELLCHECK_VERSION)/shellcheck-$(SHELLCHECK_VERSION).$$os.$$arch.tar.xz" | tar -xJ -O shellcheck-$(SHELLCHECK_VERSION)/shellcheck > $@ && chmod +x $@

$(YAMLLINT): makefile
	@command -v python3 >/dev/null || (echo "python3 is required to install yamllint (macOS: xcode CLT; Debian/Ubuntu: apt install python3-venv)" && exit 1)
	@echo "==> installing yamllint $(YAMLLINT_VERSION) into $(TOOLS_BIN)/../venv..."
	@mkdir -p $(TOOLS_BIN)
	@python3 -m venv $(TOOLS_BIN)/../venv && $(TOOLS_BIN)/../venv/bin/pip install -q yamllint==$(YAMLLINT_VERSION) && ln -sf ../venv/bin/yamllint $@

$(ZIZMOR): makefile
	@echo "==> downloading zizmor $(ZIZMOR_VERSION)..."
	@mkdir -p $(TOOLS_BIN)
	@case "$$(uname)" in Darwin) target=apple-darwin;; *) target=unknown-linux-gnu;; esac; arch=$$(uname -m); [ "$$arch" = "arm64" ] && arch=aarch64; curl -sSfL "https://github.com/zizmorcore/zizmor/releases/download/$(ZIZMOR_VERSION)/zizmor-$$arch-$$target.tar.gz" | tar -xz -O zizmor > $@ && chmod +x $@

$(TYPOS): makefile
	@echo "==> downloading typos $(TYPOS_VERSION)..."
	@mkdir -p $(TOOLS_BIN)
	@case "$$(uname)" in Darwin) target=apple-darwin;; *) target=unknown-linux-musl;; esac; arch=$$(uname -m); [ "$$arch" = "arm64" ] && arch=aarch64; curl -sSfL "https://github.com/crate-ci/typos/releases/download/$(TYPOS_VERSION)/typos-$(TYPOS_VERSION)-$$arch-$$target.tar.gz" | tar -xz -O ./typos > $@ && chmod +x $@

$(MARKDOWNLINT): makefile
	@command -v npm >/dev/null || (echo "npm is required to install markdownlint-cli2 (macOS: brew install node; Debian/Ubuntu: apt install npm)" && exit 1)
	@echo "==> installing markdownlint-cli2 $(MARKDOWNLINT_CLI2_VERSION) into $(TOOLS_BIN)/../npm..."
	@mkdir -p $(TOOLS_BIN)
	@npm install --silent --no-audit --no-fund --prefix $(TOOLS_BIN)/../npm markdownlint-cli2@$(MARKDOWNLINT_CLI2_VERSION) && ln -sf ../npm/node_modules/.bin/markdownlint-cli2 $@

help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"; printf "Usage: make \033[36m<target>\033[0m\n"} /^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-24s\033[0m%s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) }' $(MAKEFILE_LIST)

##@ Build
# the base image comes from Google's mirror of Docker Hub, and from Docker Hub itself when the mirror gives nothing, as the build workflow does it
docker: ## Build the container image with version info from git
	@echo "==> building docker image..."
	docker build --build-arg VERSION=$(GIT_VERSION) --build-arg COMMIT=$(GIT_COMMIT) -t $(IMAGE) . || docker build --build-arg REGISTRY=docker.io/library --build-arg VERSION=$(GIT_VERSION) --build-arg COMMIT=$(GIT_COMMIT) -t $(IMAGE) .

# every architecture alpine comes in. it needs buildx, and qemu to run the ones this machine is not, which the workflows set up.
# the annotations say for the set what the Dockerfile's labels say for each image: ghcr.io takes its description and its repository from them
PLATFORMS?=linux/386,linux/amd64,linux/arm/v6,linux/arm/v7,linux/arm64,linux/ppc64le,linux/riscv64,linux/s390x
TAGS?=$(IMAGE)
PUSH_ARGS=$(foreach tag,$(TAGS),-t $(tag)) --annotation "index:org.opencontainers.image.title=zfs-sleep-pool-when-idle" --annotation "index:org.opencontainers.image.description=Puts a ZFS pool's spinning disks to sleep once the whole pool has been idle for a while" --annotation "index:org.opencontainers.image.source=https://github.com/katbyte/zfs-sleep-pool-when-idle" --annotation "index:org.opencontainers.image.version=$(GIT_VERSION)" --annotation "index:org.opencontainers.image.revision=$(GIT_COMMIT)" --annotation "index:org.opencontainers.image.licenses=AGPL-3.0-only" --push
BUILDX_ARGS=--platform $(PLATFORMS) --build-arg VERSION=$(GIT_VERSION) --build-arg COMMIT=$(GIT_COMMIT) $(if $(PUSH),$(PUSH_ARGS))
docker-all: ## Build the image for every architecture in PLATFORMS; PUSH=1 also pushes it, under each name in TAGS
	@echo "==> building docker image for $(PLATFORMS)..."
	docker buildx build $(BUILDX_ARGS) . || docker buildx build --build-arg REGISTRY=docker.io/library $(BUILDX_ARGS) .

# for a machine without docker: the scripts, a systemd service that runs them, and its settings, which are left alone if they are already there
SHARE=$(DESTDIR)/usr/local/share/zfs-sleep-pool-when-idle
UNIT=$(DESTDIR)/etc/systemd/system/zfs-sleep-pool-when-idle.service
SETTINGS=$(DESTDIR)/etc/default/zfs-sleep-pool-when-idle
install: ## Install as a systemd service on this machine, to run without docker (as root)
	@echo "==> installing to $(SHARE)..."
	install -d $(SHARE) $(dir $(UNIT)) $(dir $(SETTINGS))
	install -m 755 entrypoint.sh schedule.sh trace.sh zfs-sleep-pool-when-idle.sh $(SHARE)/
	sed -e 's/@VERSION@/$(GIT_VERSION)/' -e 's/@COMMIT@/$(GIT_COMMIT)/' systemd/zfs-sleep-pool-when-idle.service > $(UNIT)
	[ -e $(SETTINGS) ] || install -m 644 systemd/zfs-sleep-pool-when-idle.env $(SETTINGS)
	@echo "==> name your pool in $(SETTINGS), then: systemctl daemon-reload && systemctl enable --now zfs-sleep-pool-when-idle"

uninstall: ## Remove the systemd service and the scripts from this machine, leaving its settings (as root)
	-systemctl disable --now zfs-sleep-pool-when-idle
	rm -rf $(SHARE) $(UNIT)

tools: $(ACTIONLINT) $(MARKDOWNLINT) $(SHELLCHECK) $(TYPOS) $(YAMLLINT) $(ZIZMOR) ## Install all pinned dev tools into .tools/bin

##@ Testing
# the tests run the image the way the compose file does, against a stand-in NAS with made-up disks and pools. they need docker, and no NAS and no disks
test: docker ## Build the image and run it against a stand-in NAS
	@echo "==> testing against a stand-in NAS..."
	@tests/test-on-a-stand-in-nas.sh $(IMAGE)

##@ Linting
# markdown checked by markdownlint: every .md the repo owns
MARKDOWN_INPUTS='*.md' '.github/**/*.md'

actionlint: $(ACTIONLINT) $(SHELLCHECK) ## Check GitHub workflows with actionlint (incl. shellcheck on run blocks)
	@echo "==> Checking workflows with actionlint..."
	@$(ACTIONLINT) -shellcheck=$(SHELLCHECK)

yamllint: $(YAMLLINT) ## Check YAML files with yamllint (config in .yamllint.yml)
	@echo "==> Checking YAML files with yamllint..."
	@$(YAMLLINT) -s .

shellcheck: $(SHELLCHECK) ## Check shell scripts with shellcheck
	@echo "==> Checking shell scripts with shellcheck..."
	@$(SHELLCHECK) *.sh tests/*.sh tests/stand-in/*

zizmor: $(ZIZMOR) ## Audit GitHub workflows for security issues with zizmor
	@echo "==> Auditing workflows with zizmor..."
	@$(ZIZMOR) .

typos: $(TYPOS) ## Check spelling in code and docs with typos (config in .typos.toml)
	@echo "==> Checking spelling with typos..."
	@$(TYPOS) || (echo; echo "Spelling errors found. Fix them with 'make typos-fix', or add false positives (names, API words) to .typos.toml."; exit 1)

typos-fix: $(TYPOS) ## Fix spelling errors found by typos
	@$(TYPOS) --write-changes

markdownlint: $(MARKDOWNLINT) ## Check the repo's markdown with markdownlint (config in .markdownlint.yml)
	@echo "==> Checking markdown with markdownlint..."
	@$(MARKDOWNLINT) $(MARKDOWN_INPUTS)

check-all: test actionlint zizmor yamllint shellcheck typos markdownlint ## Run the tests and all linters

.PHONY: help docker docker-all install uninstall tools test actionlint yamllint shellcheck zizmor typos typos-fix markdownlint check-all
