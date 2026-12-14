PWSH ?= pwsh

.PHONY: check
check:
	$(PWSH) -NoProfile -File tests/Check.ps1
