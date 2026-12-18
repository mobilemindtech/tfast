# Makefile -- tfast
#
#   make check          check the packages tfast needs (tjit, Thread, tcllib)
#   make test           run the test suites
#   make install        install the package (PKGDIR, DESTDIR)
#   make uninstall
#   make dist           source archive of HEAD, tfast-VERSION.tar.gz
#
# Variables: TCLSH (default tclsh9.0), PKGDIR (default: a directory
# tfast<version> in that Tcl's script directory, which is on its auto_path,
# else in the first auto_path entry), DESTDIR (staging root for packagers).
#
# tfast is pure Tcl: nothing to build. It needs tjit (make install in its
# repository), the Thread extension (bundled with Tcl 9) and tcllib.

TCLSH   ?= tclsh9.0
VERSION := $(shell sed -n 's/^package provide tfast //p' tfast.tcl)
PKGDIR  ?= $(shell echo 'set s [file normalize [tcl::pkgconfig get scriptdir,runtime]]; \
             set d [expr {$$s in [lmap p $$auto_path {file normalize $$p}] ? $$s : [file normalize [lindex $$auto_path 0]]}]; \
             puts [file join $$d tfast$(VERSION)]' | $(TCLSH))
FILES    = pkgIndex.tcl tfast.tcl LICENSE README.md
SUBDIRS  = http router
REQUIRES = tjit Thread logger logger::utils sha1 json

all: check

check:
	@echo 'set bad {}; foreach p {$(REQUIRES)} { \
	  if {[catch {package require $$p} v]} { lappend bad $$p; puts "missing  $$p" } else { puts "ok       $$p $$v" } }; \
	  if {[llength $$bad]} { puts "tfast needs: [join $$bad {, }] (tjit: make install in its repository; the rest: tcllib)"; exit 1 }' | $(TCLSH)

test: check
	$(TCLSH) tests/all.tcl

install:
	@test -n "$(VERSION)" || { echo "no version in tfast.tcl"; exit 1; }
	@test -n "$(PKGDIR)" || { echo "no PKGDIR: is $(TCLSH) a Tcl 9?"; exit 1; }
	mkdir -p "$(DESTDIR)$(PKGDIR)"
	cp $(FILES) "$(DESTDIR)$(PKGDIR)/"
	for d in $(SUBDIRS); do \
	  mkdir -p "$(DESTDIR)$(PKGDIR)/$$d" && cp $$d/*.tcl "$(DESTDIR)$(PKGDIR)/$$d/"; \
	done
	@echo "installed tfast $(VERSION) in $(DESTDIR)$(PKGDIR)"

uninstall:
	rm -rf "$(DESTDIR)$(PKGDIR)"

dist:
	git archive --format=tar.gz --prefix=tfast-$(VERSION)/ -o tfast-$(VERSION).tar.gz HEAD

.PHONY: all check test install uninstall dist
