# LinkUp demo pipeline. Everything here is reproducible from a clean checkout:
#
#   make -C demo all          data -> static checks -> captions -> every cut -> stills -> sheet
#   make -C demo check        static gates only: no browser, no GPU, no rendering
#   make -C demo stills       re-render only the review stills
#   make -C demo determinism  render the teaser twice and prove the sha256 matches
#   make -C demo guard        CI's naming guard, locally
#   make -C demo prototype    rebuild the self-contained interactive prototype
#   make -C demo clean        drop generated output
#
# Resource discipline (this host is shared with other agents):
#   * at most 2 workers, and 1 Chromium browser + 1 page per worker — never one process per frame
#   * ffmpeg gets -threads 2 and is recycled every --segment frames
#   * the renderer refuses to start below --min-free-mb (default 2048) and pauses mid-run if the
#     host gets tight; every child is killed on exit, error, SIGINT and SIGTERM
#
# Cuts marked "encode": "remote" in shots/cuts.json are encoded on the GPU box
# (demo/encode-remote.sh); the short cuts stay on local libx264 so a render still works when
# that box is off.

SHELL := /bin/bash
DEMO  := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
REPO  := $(patsubst %/,%,$(dir $(DEMO)))

# never /tmp: the render writes frames and parts under TMPDIR
export TMPDIR ?= $(HOME)/.cache/tmp

.PHONY: all check guard data captions cuts stills sheet manifest prototype determinism clean help

all: check cuts sheet manifest
	@echo "demo: all cuts rendered"

help:
	@sed -n '2,20p' Makefile | sed 's/^# \{0,1\}//'

# ---- gates that need no browser and no GPU -------------------------------------------------
check: guard data captions prototype
	@node $(DEMO)/tools/check-scenes.mjs

guard:
	@cd $(REPO) && hits=$$(git grep -n -I -F 'Linkup' -- . \
	    ':!docs/design/terminology.md' ':!.github/workflows/ci.yml' 2>/dev/null \
	    | grep -v -F 'Hackstage-Bagheruta/Linkup' || true); \
	  if [ -n "$$hits" ]; then echo "$$hits"; echo "guard: mixed-case spelling found (display copy is 'LinkUp')"; exit 1; fi; \
	  echo "guard: no mixed-case 'Linkup'"

data:
	@node $(DEMO)/tools/gen-data.mjs
	@node $(DEMO)/tools/gen-data.mjs --check

captions:
	@node $(DEMO)/tools/gen-srt.mjs

prototype: data
	@node $(DEMO)/tools/build-prototype.mjs
	@node $(DEMO)/tools/build-prototype.mjs --check

# ---- rendering -----------------------------------------------------------------------------
cuts: data captions
	@node $(DEMO)/tools/render.mjs all

stills: data
	@node $(DEMO)/tools/render.mjs stills all

sheet: cuts
	@node $(DEMO)/tools/contact-sheet.mjs

manifest:
	@node $(DEMO)/tools/manifest.mjs

determinism:
	@bash $(DEMO)/tools/determinism.sh

clean:
	rm -rf $(DEMO)/out
	@echo "demo: cleaned out/"
