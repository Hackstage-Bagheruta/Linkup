.PHONY: all prepare prototype test clean

PY ?= node

all: prototype
	$(PY) render.mjs --all

prepare:
	$(PY) prepare.mjs

prototype:
	$(PY) prepare.mjs
	$(PY) build_prototype.mjs

test:
	$(PY) render.mjs --determinism

clean:
	rm -rf out/frames out/determinism-a out/determinism-b
	rm -f out/*.mp4 out/contact-sheet.png out/walkthrough.srt out/manifest.json
