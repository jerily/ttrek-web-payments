PREFIX ?= /usr/local
DESTDIR ?=
TCLSH ?= ttrek run tclsh9.1
NODE ?= node
PACKAGE_DIR = $(DESTDIR)$(PREFIX)/lib/ttrek-web-payments0.2.6

.PHONY: all install test
all:
	@echo "Tcl package. Run make install."

install:
	install -d "$(PACKAGE_DIR)/library"
	cp -R i18n "$(PACKAGE_DIR)/"
	install -m 644 pkgIndex.tcl LICENSE "$(PACKAGE_DIR)/"
	install -m 644 library/*.tcl "$(PACKAGE_DIR)/library/"
	install -d "$(PACKAGE_DIR)/assets" "$(PACKAGE_DIR)/sql" "$(PACKAGE_DIR)/templates" "$(PACKAGE_DIR)/api"
	install -m 644 assets/* "$(PACKAGE_DIR)/assets/"
	install -m 644 templates/*.jinja "$(PACKAGE_DIR)/templates/"
	install -m 644 api/*.json "$(PACKAGE_DIR)/api/"
	install -m 644 sql/*.json "$(PACKAGE_DIR)/sql/"
	install -d "$(PACKAGE_DIR)/sql/migrations"
	install -m 644 sql/migrations/*.json "$(PACKAGE_DIR)/sql/migrations/"
	$(RM) "$(PACKAGE_DIR)/docs/ttrek-web-payments.md"
	install -m 644 app.json "$(PACKAGE_DIR)/"

test:
	$(TCLSH) "$(CURDIR)/tests/all.tcl"
	$(TCLSH) "$(CURDIR)/tests/stripe-module.tcl" | $(NODE) --experimental-vm-modules "$(CURDIR)/tests/checkout.test.cjs" --stripe-module-stdin
