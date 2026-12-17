.PHONY: all deps fmt-check specs lint compile coverage dialyzer smoke install
MIX ?= mix

deps:
	$(MIX) deps.get

fmt-check:
	$(MIX) format --check-formatted

specs:
	$(MIX) specs.check --paths lib

lint:
	$(MIX) credo --strict

compile:
	$(MIX) compile --warnings-as-errors

coverage:
	$(MIX) test --cover

dialyzer:
	$(MIX) dialyzer --format short

smoke:
	$(MIX) escript.build
	node --test test/poweragent-budget.test.mjs test/execute-plan.test.cjs
	python3 -B -m unittest discover -s test -p 'test*.py'
	node test/cli_smoke.mjs

install:
	./scripts/install.sh

all:
	$(MAKE) deps
	$(MAKE) fmt-check
	$(MAKE) compile
	$(MAKE) specs
	$(MAKE) lint
	$(MAKE) coverage
	$(MAKE) dialyzer
	$(MAKE) smoke
