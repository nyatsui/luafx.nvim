.PHONY: test test-file

NVIM ?= nvim

test:
	$(NVIM) --headless -u NONE --cmd "set rtp+=." -l tests/run.lua

test-file:
	$(NVIM) --headless -u NONE --cmd "set rtp+=." -l tests/run.lua $(F)
