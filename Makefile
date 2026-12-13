# SPDX-License-Identifier: GPL-3.0
# Copyright (c) 2026 Schubert Anselme <schubert@anselm.es>

NAMESPACE ?= kcm-system
KGST ?= oci://ghcr.io/labsonline/charts/kgst
KGST_VERSION ?= 2.0.2
TEMPLATES := $(shell grep -E "^[a-z]" config/service-templates.txt)

.DEFAULT_GOAL := help
.PHONY: help templates uninstall-templates

help: ## List targets
	@grep -hE "^[a-z-]+:.*##" $(MAKEFILE_LIST) | awk -F ":.*## " '{printf "%-22s %s\n", $$1, $$2}'

templates: ## Install every service template listed in config/service-templates.txt
	@set -e; for template in $(TEMPLATES); do \
		chart=$${template%%:*}; version=$${template#*:}; \
		helm upgrade --install --namespace $(NAMESPACE) "$$chart-$$(echo $$version | tr . -)" \
			$(KGST) --version $(KGST_VERSION) --set "kgst.chart=$$template"; \
	done

uninstall-templates: ## Uninstall the service template releases
	@for template in $(TEMPLATES); do \
		chart=$${template%%:*}; version=$${template#*:}; \
		helm uninstall --namespace $(NAMESPACE) --ignore-not-found "$$chart-$$(echo $$version | tr . -)"; \
	done
