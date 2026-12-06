;;; forge-cp-test.el --- ERT test suite manifest for forge-cp -*- lexical-binding: t; -*-

;;; Commentary:
;; Thin manifest loading all per-module ERT test suites under `test/'.
;; Individual suites can also be loaded standalone:
;;   make test TEST_FILE=test/forge-cp-ui-test.el

;;; Code:

(require 'forge-cp-core-test)
(require 'forge-cp-git-test)
(require 'forge-cp-github-test)
(require 'forge-cp-pane-test)
(require 'forge-cp-compose-test)
(require 'forge-cp-agy-state-test)
(require 'forge-cp-triage-test)
(require 'forge-cp-ui-test)
(require 'forge-cp-inspect-test)
(require 'forge-cp-agy-test)
(require 'forge-cp-capture-test)
(require 'forge-cp-doom-test)
(require 'forge-cp-commands-test)

(provide 'forge-cp-test)
;;; forge-cp-test.el ends here
