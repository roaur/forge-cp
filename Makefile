EMACS ?= emacs
DOOM_STRAIGHT_BUILD ?= $(firstword $(wildcard $(HOME)/.config/emacs/.local/straight/build-*))
DEPS_DIRS ?= $(foreach pkg,compat cond-let llama magit-section transient,$(wildcard $(DOOM_STRAIGHT_BUILD)/$(pkg)))
LOAD_FLAGS := -L . $(foreach d,$(DEPS_DIRS),-L $(d))
ERT_SELECTOR ?= t
TEST_FILE ?= test/forge-cp-test.el

SRCS := forge-cp-core.el \
        forge-cp-git.el \
        forge-cp-github.el \
        forge-cp-pane.el \
        forge-cp-compose.el \
        forge-cp-agy-state.el \
        forge-cp-triage.el \
        forge-cp-ui.el \
        forge-cp-inspect.el \
        forge-cp-agy.el \
        forge-cp-capture.el \
        forge-cp-doom.el \
        forge-cp-commands.el \
        forge-cp.el

.PHONY: test compile clean

test:
	ERT_SELECTOR='$(ERT_SELECTOR)' $(EMACS) -Q --batch $(LOAD_FLAGS) -L test \
		-l $(TEST_FILE) \
		--eval '(let ((sel (getenv "ERT_SELECTOR"))) (ert-run-tests-batch-and-exit (if (or (null sel) (equal sel "") (equal sel "t")) t sel)))'

compile:
	$(EMACS) -Q --batch $(LOAD_FLAGS) \
		--eval "(setq byte-compile-error-on-warn nil)" \
		-f batch-byte-compile $(SRCS)

clean:
	rm -f *.elc test/*.elc
