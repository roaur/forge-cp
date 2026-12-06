EMACS ?= emacs
DOOM_STRAIGHT_BUILD ?= $(firstword $(wildcard $(HOME)/.config/emacs/.local/straight/build-*))
DEPS_DIRS ?= $(foreach pkg,compat cond-let llama magit-section transient,$(wildcard $(DOOM_STRAIGHT_BUILD)/$(pkg)))
LOAD_FLAGS := -L . $(foreach d,$(DEPS_DIRS),-L $(d))

SRCS := forge-cp-core.el \
        forge-cp-git.el \
        forge-cp-github.el \
        forge-cp-inspect.el \
        forge-cp-ui.el \
        forge-cp-agy.el \
        forge-cp-capture.el \
        forge-cp-doom.el \
        forge-cp.el

.PHONY: test compile clean

test:
	$(EMACS) -Q --batch $(LOAD_FLAGS) -L test \
		-l test/forge-cp-test.el \
		-f ert-run-tests-batch-and-exit

compile:
	$(EMACS) -Q --batch $(LOAD_FLAGS) \
		--eval "(setq byte-compile-error-on-warn nil)" \
		-f batch-byte-compile $(SRCS)

clean:
	rm -f *.elc test/*.elc
