PWSH ?= pwsh
RUFF ?= ruff

.PHONY: check lint
check:
	$(PWSH) -NoProfile -File tests/Check.ps1

lint:
	$(PWSH) -NoProfile -File scripts/Lint.ps1
	$(RUFF) check .
	$(RUFF) format --check .
