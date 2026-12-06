;;; forge-cp-agy-state.el --- Antigravity Desktop hook state reader & poller -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Reads Antigravity Desktop hook state files written by
;; `contrib/antigravity/forge-cp-agy-hook.py', normalizes WSL/Windows
;; workspace paths, tracks acknowledged waiting/error alerts, and notifies
;; UI/modeline subscribers via `forge-cp-agy-state-change-hook'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'forge-cp-core)

;;;; State & Hooks

(defvaralias 'forge-cp-ui--agy-states 'forge-cp-agy-state--states)
(defvar forge-cp-agy-state--states nil
  "Cached alist of normalized workspace paths to Antigravity Desktop state plists.")

(defvaralias 'forge-cp-ui--agy-acked 'forge-cp-agy-state--acked)
(defvar forge-cp-agy-state--acked (make-hash-table :test 'equal)
  "Map of Antigravity `conversationId' to last acknowledged `updatedAt' timestamp.")

(defvar forge-cp-agy-state-change-hook nil
  "Normal hook run when Antigravity Desktop hook state changes or is acknowledged.")

;;;; Hook State Reader, Acknowledgement & Poller

(defun forge-cp-agy-state--normalize-path-key (path)
  "Normalize PATH for workspace matching (case-insensitive under `/mnt/')."
  (when (and (stringp path) (not (string-empty-p path)))
    (let* ((expanded (condition-case nil
                         (file-truename (expand-file-name path))
                       (error (expand-file-name path))))
           (clean (directory-file-name expanded)))
      (if (string-match-p "\\`/mnt/[A-Za-z]\\(?:/\\|\\'\\)" clean)
          (downcase clean)
        clean))))

(defalias 'forge-cp-ui--normalize-path-key #'forge-cp-agy-state--normalize-path-key)

(defun forge-cp-agy-state-read (&optional dir now)
  "Read live Antigravity Desktop conversation states from DIR.
Returns a sorted alist of `(NORMALIZED-PATH . PLIST)' where PLIST has
`:status' (`'running', `'waiting', `'error'), `:conversation-id', and
`:updated-at'."
  (let ((state-dir (or dir forge-cp-antigravity-state-dir))
        (cur-time (or now (float-time)))
        (stale-limit (max 60 (or forge-cp-antigravity-stale-seconds 7200)))
        (run-limit (max 30 (or forge-cp-antigravity-running-timeout-seconds 600)))
        (by-ws (make-hash-table :test 'equal)))
    (when (and (stringp state-dir) (file-directory-p state-dir))
      (dolist (file (directory-files state-dir t "\\.json\\'"))
        (ignore-errors
          (let* ((raw (with-temp-buffer
                        (insert-file-contents file)
                        (buffer-string)))
                 (parsed (json-parse-string raw
                                            :object-type 'alist
                                            :array-type 'list
                                            :null-object nil
                                            :false-object nil))
                 (conv-id (alist-get 'conversationId parsed))
                 (workspaces (alist-get 'workspaces parsed))
                 (raw-status (alist-get 'status parsed))
                 (updated-at (or (alist-get 'updatedAt parsed) 0.0))
                 (age (- cur-time updated-at))
                 (status (cond
                          ((> age stale-limit) nil)
                          ((equal raw-status "running")
                           (when (<= age run-limit) 'running))
                          ((equal raw-status "waiting") 'waiting)
                          ((equal raw-status "error") 'error)
                          (t nil))))
            (when (and status workspaces)
              (dolist (ws workspaces)
                (when-let* ((key (forge-cp-agy-state--normalize-path-key ws)))
                  (let ((existing (gethash key by-ws)))
                    (when (or (null existing)
                              (> updated-at (or (plist-get existing :updated-at) 0.0)))
                      (puthash key
                               (list :status status
                                     :conversation-id conv-id
                                     :updated-at updated-at)
                               by-ws))))))))))
    (let ((alist nil))
      (maphash (lambda (k v) (push (cons k v) alist)) by-ws)
      (sort alist (lambda (a b) (string< (car a) (car b)))))))

(defalias 'forge-cp-ui-read-antigravity-states #'forge-cp-agy-state-read)

(defun forge-cp-agy-state-status-for-path (wt-path &optional states)
  "Return active Antigravity Desktop state plist matching WT-PATH, or nil."
  (when-let* ((wt-key (forge-cp-agy-state--normalize-path-key wt-path)))
    (let ((wt-prefix (concat wt-key "/"))
          (best nil))
      (dolist (entry (or states forge-cp-agy-state--states))
        (let ((ws-key (car entry))
              (info (cdr entry)))
          (when (or (string= ws-key wt-key)
                    (string-prefix-p wt-prefix ws-key))
            (let* ((conv-id (plist-get info :conversation-id))
                   (updated-at (or (plist-get info :updated-at) 0.0))
                   (status (plist-get info :status))
                   (acked-at (and conv-id (gethash conv-id forge-cp-agy-state--acked))))
              (unless (and (memq status '(waiting error))
                           acked-at
                           (>= acked-at updated-at))
                (when (or (null best)
                          (> updated-at (or (plist-get best :updated-at) 0.0)))
                  (setq best info)))))))
      best)))

(defalias 'forge-cp-ui-antigravity-status-for-path #'forge-cp-agy-state-status-for-path)

(defun forge-cp-agy-state-ack-for-cr (cr)
  "Acknowledge any waiting/error Antigravity Desktop alert on CR's worktree."
  (when-let* ((wt (and cr (forge-cp-cr-worktree cr)))
              (wt-path (forge-cp-worktree-path wt))
              (info (forge-cp-agy-state-status-for-path wt-path))
              (conv-id (plist-get info :conversation-id)))
    (when (memq (plist-get info :status) '(waiting error))
      (puthash conv-id (or (plist-get info :updated-at) (float-time))
               forge-cp-agy-state--acked)
      (run-hooks 'forge-cp-agy-state-change-hook)
      t)))

(defalias 'forge-cp-ui--ack-antigravity-for-cr #'forge-cp-agy-state-ack-for-cr)

(defun forge-cp-agy-state-poll ()
  "Refresh cached Antigravity Desktop states and notify subscribers if changed.
Returns non-nil when the cached state changed."
  (let ((fresh (forge-cp-agy-state-read)))
    (unless (equal fresh forge-cp-agy-state--states)
      (setq forge-cp-agy-state--states fresh)
      (run-hooks 'forge-cp-agy-state-change-hook)
      t)))

(defalias 'forge-cp-ui-poll-antigravity-states #'forge-cp-agy-state-poll)

(provide 'forge-cp-agy-state)
;;; forge-cp-agy-state.el ends here
