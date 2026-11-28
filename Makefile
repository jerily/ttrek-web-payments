PREFIX ?= /usr/local
DESTDIR ?=
TCLSH ?= ttrek run tclsh9.1
NODE ?= node
PACKAGE_DIR = $(DESTDIR)$(PREFIX)/lib/ttrek-web-payments0.1.11

.PHONY: all install test
all:
	@echo "Tcl package. Run make install."

install:
	install -d "$(PACKAGE_DIR)/library"
	install -m 644 pkgIndex.tcl "$(PACKAGE_DIR)/"
	install -m 644 library/*.tcl "$(PACKAGE_DIR)/library/"
	install -d "$(PACKAGE_DIR)/assets" "$(PACKAGE_DIR)/sql" "$(PACKAGE_DIR)/templates" "$(PACKAGE_DIR)/schemas"
	install -m 644 assets/* "$(PACKAGE_DIR)/assets/"
	install -m 644 templates/*.jinja "$(PACKAGE_DIR)/templates/"
	install -m 644 schemas/*.json "$(PACKAGE_DIR)/schemas/"
	install -m 644 sql/*.json "$(PACKAGE_DIR)/sql/"
	install -d "$(PACKAGE_DIR)/docs"
	install -m 644 docs/*.md "$(PACKAGE_DIR)/docs/"
	install -m 644 app.json "$(PACKAGE_DIR)/"

test:
	$(TCLSH) "$(CURDIR)/tests/all.tcl"
	$(NODE) "$(CURDIR)/tests/checkout.test.cjs"
