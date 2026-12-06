;;; forge-cp-pane-test.el --- ERT tests for forge-cp-pane -*- lexical-binding: t; -*-

;;; Commentary:
;; Standalone unit tests for right-split pane management, 3-layer per-worktree
;; `ghostel' shell/agent separation, status radar, and decoupling callbacks.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-pane)

(defvar ghostel--command-running)

(ert-deftest forge-cp-test-agent-separation-and-status ()
  ;; Deterministic names keep shell and agent buffers completely separate.
  (should (equal (forge-cp-ui--ghostel-buffer-name "/tmp/wt/gh-1" "roaur/ha-collector" 'shell)
                 "*ghostel:ha-collector:gh-1*"))
  (should (equal (forge-cp-ui--ghostel-buffer-name "/tmp/wt/gh-1" "roaur/ha-collector" 'agent)
                 "*ghostel-agent:ha-collector:gh-1*"))
  ;; Role isolation + status state machine
  (with-temp-buffer
    (setq-local forge-cp-ghostel-role 'agent)
    (should (forge-cp-ui--ghostel-role-matches-p (current-buffer) 'agent))
    (should-not (forge-cp-ui--ghostel-role-matches-p (current-buffer) 'shell))
    (setq-local forge-cp-agent-state 'waiting)
    (should (eq (forge-cp-ui-agent-status (current-buffer)) 'waiting))
    (setq-local forge-cp-agent-state 'idle)
    (setq-local forge-cp-agent-last-activity (float-time))
    (should (eq (forge-cp-ui-agent-status (current-buffer)) 'running))
    (setq-local forge-cp-agent-last-activity 0.0)
    (setq-local ghostel--command-running t)
    (should (eq (forge-cp-ui-agent-status (current-buffer)) 'active))
    (setq-local ghostel--command-running nil)
    (should (eq (forge-cp-ui-agent-status (current-buffer)) 'idle))))

(ert-deftest forge-cp-test-pane-right-split-and-callbacks ()
  (let* ((cp-buf (get-buffer-create forge-cp-buffer-name))
         (target-buf (generate-new-buffer " *forge-cp-pane-target*"))
         (rerender-count 0)
         (hook-count 0)
         (forge-cp-pane-rerender-fn (lambda () (cl-incf rerender-count)))
         (forge-cp-ui-state-change-hook (list (lambda () (cl-incf hook-count))))
         (forge-cp-ui--activity-render-timer nil))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer cp-buf)
          ;; Sticky parameter on *forge-control-plane* window must be ignored.
          (set-window-parameter (selected-window) 'forge-cp-right-pane t)
          (should (null (forge-cp-ui--find-right-pane)))
          (set-window-parameter (selected-window) 'forge-cp-right-pane nil)
          ;; Display target buffer in reusable right split.
          (let ((win (forge-cp--display-in-right-pane target-buf)))
            (should (window-live-p win))
            (should (eq (forge-cp-ui--find-right-pane) win))
            (should (eq (window-buffer win) target-buf))
            (should (window-parameter win 'magit-dedicated))
            (should (window-parameter win 'quit-restore)))
          ;; Focus waiting-clear updates state, runs hook, and triggers rerender callback.
          (with-current-buffer target-buf
            (setq-local forge-cp-ghostel-role 'agent
                        forge-cp-agent-state 'waiting))
          (forge-cp-ui-clear-waiting-on-focus)
          (should (eq (buffer-local-value 'forge-cp-agent-state target-buf) 'idle))
          (should (= hook-count 1))
          (when (timerp forge-cp-ui--activity-render-timer)
            (let ((fn (timer--function forge-cp-ui--activity-render-timer)))
              (cancel-timer forge-cp-ui--activity-render-timer)
              (setq forge-cp-ui--activity-render-timer nil)
              (funcall fn)))
          (should (= rerender-count 1)))
      (when (timerp forge-cp-ui--activity-render-timer)
        (cancel-timer forge-cp-ui--activity-render-timer)
        (setq forge-cp-ui--activity-render-timer nil))
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf))
      (when (buffer-live-p target-buf) (kill-buffer target-buf)))))

(ert-deftest forge-cp-test-pane-agent-on-start-callback ()
  (let* ((tmp-dir (make-temp-file "forge-cp-pane-wt-" t))
         (cp-buf (get-buffer-create forge-cp-buffer-name))
         (agent-buf (generate-new-buffer " *mock-ghostel-agent*"))
         (tkt (forge-cp-ticket-create :id "roaur/app#9" :short-id "app#9"
                                      :repo "roaur/app" :number 9 :title "Agent"))
         (started-via-hook nil)
         (started-via-arg nil)
         (rerender-count 0)
         (forge-cp-pane-rerender-fn (lambda () (cl-incf rerender-count)))
         (forge-cp-pane-on-agent-start-fn (lambda (x) (setq started-via-hook x))))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer cp-buf)
          (cl-letf (((symbol-function 'forge-cp-ui--prompt-agent-command)
                     (lambda () '("opencode" . "opencode")))
                    ((symbol-function 'require)
                     (lambda (feat &optional _fn _noerr)
                       (or (eq feat 'ghostel)
                           (featurep feat))))
                    ((symbol-function 'ghostel)
                     (lambda (&optional _arg)
                       (switch-to-buffer agent-buf)
                       agent-buf))
                    ((symbol-function 'forge-cp-ui--ghostel-live-p)
                     (lambda (_b) nil)))
            ;; Default callback via `forge-cp-pane-on-agent-start-fn'
            (forge-cp-ui--open-or-toggle-agent tmp-dir "roaur/app" nil tkt)
            (should (eq started-via-hook tkt))
            (should (= rerender-count 1))
            (should (eq (buffer-local-value 'forge-cp-ghostel-role agent-buf) 'agent))
            (should (equal (buffer-local-value 'forge-cp-agent-label agent-buf) "opencode"))
            ;; Explicit `on-start' argument overrides `forge-cp-pane-on-agent-start-fn'
            (setq started-via-hook nil)
            (forge-cp-ui--open-or-toggle-agent
             tmp-dir "roaur/app" nil tkt
             (lambda (x) (setq started-via-arg x)))
            (should (eq started-via-arg tkt))
            (should (null started-via-hook))))
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf))
      (when (buffer-live-p agent-buf) (kill-buffer agent-buf))
      (when (file-directory-p tmp-dir) (delete-directory tmp-dir t)))))

(provide 'forge-cp-pane-test)
;;; forge-cp-pane-test.el ends here
