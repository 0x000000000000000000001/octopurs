HTDOCS ?= $(if $(OCTOPURS_HTDOCS),$(OCTOPURS_HTDOCS),$(if $(wildcard $(CURDIR)/../gopurs/gopurs/bin/gopurs),$(shell cd .. && pwd),$(if $(wildcard $(CURDIR)/../../gopurs/gopurs/bin/gopurs),$(shell cd ../.. && pwd),$(shell cd .. && pwd))))
GOPURS ?= $(HTDOCS)/gopurs/gopurs/bin/gopurs
SPAGO_P ?= $(HTDOCS)/gopurs/gopurs/.spago/p
MU_DIR ?= $(HTDOCS)/mu
PURLOG_DIR ?= $(HTDOCS)/purlog

PURE_SRCS := \
  $(SPAGO_P)/bifunctors-6.1.0/src/**/*.purs \
  $(SPAGO_P)/const-6.0.0/src/**/*.purs \
  $(SPAGO_P)/contravariant-6.0.0/src/**/*.purs \
  $(SPAGO_P)/control-6.0.0/src/**/*.purs \
  $(SPAGO_P)/distributive-6.0.0/src/**/*.purs \
  $(SPAGO_P)/either-6.1.0/src/**/*.purs \
  $(SPAGO_P)/exists-6.0.0/src/**/*.purs \
  $(SPAGO_P)/functors-5.0.0/src/**/*.purs \
  $(SPAGO_P)/gen-4.0.0/src/**/*.purs \
  $(SPAGO_P)/identity-6.0.0/src/**/*.purs \
  $(SPAGO_P)/invariant-6.0.0/src/**/*.purs \
  $(SPAGO_P)/lists-7.0.0/src/**/*.purs \
  $(SPAGO_P)/maybe-6.0.0/src/**/*.purs \
  $(SPAGO_P)/newtype-5.0.0/src/**/*.purs \
  $(SPAGO_P)/nonempty-7.0.0/src/**/*.purs \
  $(SPAGO_P)/orders-6.0.0/src/**/*.purs \
  $(SPAGO_P)/profunctor-6.0.1/src/**/*.purs \
  $(SPAGO_P)/safe-coerce-2.0.0/src/**/*.purs \
  $(SPAGO_P)/tailrec-6.1.0/src/**/*.purs \
  $(SPAGO_P)/tuples-7.0.0/src/**/*.purs \
  $(SPAGO_P)/type-equality-4.0.1/src/**/*.purs

GO_PKGS := arrays console effect enums exceptions foldable-traversable functions integers lazy numbers ordered-collections partial prelude refs st strings unfoldable unsafe-coerce
GO_SRCS := $(foreach p,$(GO_PKGS),$(HTDOCS)/gopurs/gopurs-$(p)/src/**/*.purs)

SOURCES_FLAGS := \
  --sources "src/**/*.purs" \
  --sources "$(MU_DIR)/src/**/*.purs" \
  --sources "$(PURLOG_DIR)/src/**/*.purs" \
  $(foreach s,$(PURE_SRCS),--sources "$(s)") \
  $(foreach s,$(GO_SRCS),--sources "$(s)")

.PHONY: build inspect poc test release-bundle release-bundle-native clean

build:
	@mkdir -p bin
	"$(GOPURS)" $(SOURCES_FLAGS) --release --main Main --output output -o bin/octopurs

build-dev:
	@mkdir -p bin
	"$(GOPURS)" $(SOURCES_FLAGS) --dev --main Main --output output -o bin/octopurs

inspect: build
	OCTOPURS_HOME="$(CURDIR)" OCTOPURS_HTDOCS="$(HTDOCS)" ./bin/octopurs inspect examples/invoice-pipeline

poc: build
	OCTOPURS_HOME="$(CURDIR)" OCTOPURS_HTDOCS="$(HTDOCS)" ./bin/octopurs run examples/invoice-pipeline

test: build
	OCTOPURS_HOME="$(CURDIR)" OCTOPURS_HTDOCS="$(HTDOCS)" bash tests/run-tests.sh

release-bundle: build
	OCTOPURS_HTDOCS="$(HTDOCS)" bash scripts/package-release.sh --mode portable

release-bundle-native: build
	OCTOPURS_HTDOCS="$(HTDOCS)" bash scripts/package-release.sh --mode native

clean:
	rm -rf output dist bin/octopurs examples/invoice-pipeline/.octopurs
