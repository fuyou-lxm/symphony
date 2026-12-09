.PHONY: all deps fmt-check specs lint compile coverage dialyzer smoke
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
	node test/cli_smoke.mjs

all: deps fmt-check specs lint compile coverage dialyzer smoke
