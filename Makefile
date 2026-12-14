IMAGE     ?= localhost/pi-fedora45
PI_VERSION ?= 1.10.0
KUBECTL_VERSION ?= 1.36

.PHONY: build run shell clean lint test help

help:
	@echo "make build                 Build the $(IMAGE) image"
	@echo "make build PI_VERSION=x    Build with a specific pi version"
	@echo "make build KUBECTL_VERSION=x  Select kubectl minor version"
	@echo "make run ARGS='...'        Build (if needed) then run: pi-run.sh ARGS"
	@echo "make shell ARGS='...'      Build then open a debug shell in the container"
	@echo "make lint                  Syntax-check / shellcheck the scripts"
	@echo "make test                  Run an offline interactive smoke test"
	@echo "make clean                 Remove the image"

build:
	podman build -t $(IMAGE) --build-arg PI_VERSION=$(PI_VERSION) --build-arg KUBECTL_VERSION=$(KUBECTL_VERSION) -f Containerfile .

run: build
	./pi-run.sh --image $(IMAGE) $(ARGS)

shell: build
	./pi-run.sh --image $(IMAGE) --shell $(ARGS)

lint:
	@bash -n pi-run.sh && bash -n entrypoint.sh && echo "bash syntax OK"
	@if command -v shellcheck >/dev/null 2>&1; then shellcheck pi-run.sh entrypoint.sh && echo "shellcheck OK"; \
	 else echo "(shellcheck not installed)"; fi

test:
	python3 tests/interactive-smoke.py $(IMAGE)
	bash tests/ssh-config.sh $(IMAGE)
	bash tests/tls-trust.sh $(IMAGE)
	bash tests/workspaces.sh $(IMAGE)

clean:
	-podman rmi $(IMAGE) 2>/dev/null