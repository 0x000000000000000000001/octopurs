HTDOCS ?= $(shell cd .. && pwd)
GOPURS ?= $(HTDOCS)/gopurs/gopurs/bin/gopurs
SPAGO_P ?= $(HTDOCS)/gopurs/gopurs/.spago/p
MU_DIR ?= $(HTDOCS)/mu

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
  $(foreach s,$(PURE_SRCS),--sources "$(s)") \
  $(foreach s,$(GO_SRCS),--sources "$(s)")

.PHONY: build inspect poc test clean

build:
	@mkdir -p bin
	"$(GOPURS)" $(SOURCES_FLAGS) --release --main Main --output output -o bin/omnipurs

build-dev:
	@mkdir -p bin
	"$(GOPURS)" $(SOURCES_FLAGS) --dev --main Main --output output -o bin/omnipurs

inspect: build
	OMNIPURS_HOME="$(CURDIR)" OMNIPURS_HTDOCS="$(HTDOCS)" ./bin/omnipurs inspect examples/invoice-pipeline

poc: build
	OMNIPURS_HOME="$(CURDIR)" OMNIPURS_HTDOCS="$(HTDOCS)" ./bin/omnipurs run examples/invoice-pipeline

test: build
	OMNIPURS_HOME="$(CURDIR)" OMNIPURS_HTDOCS="$(HTDOCS)" bash tests/run-tests.sh

clean:
	rm -rf output bin/omnipurs examples/invoice-pipeline/.omnipurs
