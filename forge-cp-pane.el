;;; forge-cp-pane.el --- Reusable right-split pane & per-worktree Ghostel integration -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Hidden-until-needed reusable ~50% right split manager and 3-layer
;; per-worktree `ghostel' shell / coding-agent terminal integration for
;; `forge-cp'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'forge-cp-core)
(require 'forge-cp-git)

;;;; External Declarations

(defvar ghostel-buffer-name)
(defvar ghostel-buffer-name-function)
(defvar ghostel--process)
(defvar ghostel--command-running)
(defvar ghostel-command-start-functions)
(defvar ghostel-command-finish-functions)
(defvar ghostel-exit-functions)

(declare-function ghostel "ghostel" (&optional arg))
(declare-function ghostel-send-string "ghostel" (string))
(declare-function persp-add-buffer "persp-mode" (buff-or-buffs &optional perspective switchorno))

;;;; Constants, State & Decoupling Callbacks

(defconst forge-cp-buffer-name "*forge-control-plane*"
  "Name of the Git Control Plane buffer.")

(defvar-local forge-cp-worktree-path-stamp nil
  "Permanent buffer-local truename of the worktree owning a `ghostel' buffer.")
(put 'forge-cp-worktree-path-stamp 'permanent-local t)

(defvar-local forge-cp-ghostel-role nil
  "Role of a managed `ghostel' buffer: `'shell' or `'agent'.")
(put 'forge-cp-ghostel-role 'permanent-local t)

(defvar-local forge-cp-agent-state nil
  "Attention state for a managed agent `ghostel' buffer: `'waiting' or `'idle'.")
(put 'forge-cp-agent-state 'permanent-local t)

(defvar-local forge-cp-agent-last-activity 0.0
  "Float epoch time of the most recent PTY redraw in an agent buffer.")
(put 'forge-cp-agent-last-activity 'permanent-local t)

(defvar-local forge-cp-agent-label nil
  "Display label (e.g. \"opencode\", \"hermes\") for an agent `ghostel' buffer.")
(put 'forge-cp-agent-label 'permanent-local t)

(defvar-local forge-cp-ghostel-hidden nil
  "Non-nil while a managed `ghostel' buffer's right pane is hidden.
Toggling a shell/agent off deletes the pane but keeps the buffer/process
alive so the next toggle reuses it; while hidden the `[term]'/`[agent:...]'
board badges are suppressed until it is shown again.")
(put 'forge-cp-ghostel-hidden 'permanent-local t)

(defvar forge-cp-ui--activity-render-timer nil
  "Debounced timer for lightweight UI badge refreshes on agent activity.")

(defvar forge-cp-ui--idle-recheck-timer nil
  "Timer that re-renders badges after `forge-cp-agent-active-window-seconds'.")

(defvar forge-cp-ui-state-change-hook nil
  "Normal hook run after `*forge-control-plane*' renders or agent states change.")

(defvar forge-cp-pane-rerender-fn nil
  "Optional callback `(fn)' to re-render `*forge-control-plane*' from cache.")

(defvar forge-cp-pane-on-agent-start-fn nil
  "Optional callback `(fn ticket)' invoked when a fresh agent session starts.")

;;;; 3-Layer Per-Worktree Ghostel Integration

(defun forge-cp-ui--truename-dir (path)
  "Return canonical directory truename for PATH, or nil."
  (when (and (stringp path) (not (string-empty-p path)))
    (file-name-as-directory
     (condition-case nil
         (file-truename (expand-file-name path))
       (error (expand-file-name path))))))

(defun forge-cp-ui--ghostel-live-p (buf)
  "Return non-nil if BUF is a live `ghostel-mode' buffer with a live process."
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (and (derived-mode-p 'ghostel-mode)
              (boundp 'ghostel--process)
              (process-live-p ghostel--process)))))

(defun forge-cp-ui--ghostel-buffer-name (wt-path repo &optional role)
  "Compute deterministic `ghostel' buffer name for WT-PATH, REPO, and ROLE.
ROLE is `'shell' (default) or `'agent'."
  (let* ((repo-short (if (and (stringp repo) (not (string-empty-p repo)))
                         (file-name-nondirectory repo)
                       "repo"))
         (wt-base (file-name-nondirectory (directory-file-name wt-path)))
         (prefix (if (eq role 'agent) "*ghostel-agent:" "*ghostel:")))
    (format "%s%s:%s*" prefix repo-short wt-base)))

(defun forge-cp-ui--ghostel-role-matches-p (buf role)
  "Return non-nil if BUF matches ROLE (`'shell' or `'agent')."
  (let ((buf-role (buffer-local-value 'forge-cp-ghostel-role buf)))
    (if (eq role 'agent)
        (eq buf-role 'agent)
      (not (eq buf-role 'agent)))))

(defun forge-cp-ui-find-ghostel-buffer (wt-path &optional repo role)
  "Locate a live `ghostel' buffer for WT-PATH and ROLE (`'shell' or `'agent').
1. Buffer with `forge-cp-worktree-path-stamp' matching truename and ROLE.
2. Buffer with deterministic name for ROLE.
3. For `'shell' only: live `ghostel-mode' buffer inside WT-PATH (non-agent)."
  (when (and (stringp wt-path) (not (string-empty-p wt-path)))
    (let* ((role (or role 'shell))
           (target-true (forge-cp-ui--truename-dir wt-path))
           (det-name (forge-cp-ui--ghostel-buffer-name wt-path repo role))
           (bufs (buffer-list)))
      (or
       ;; Layer 1: permanent worktree path stamp + role
       (cl-find-if
        (lambda (b)
          (and (forge-cp-ui--ghostel-live-p b)
               (forge-cp-ui--ghostel-role-matches-p b role)
               (let ((stamp (buffer-local-value 'forge-cp-worktree-path-stamp b)))
                 (and stamp (string= (forge-cp-ui--truename-dir stamp) target-true)))))
        bufs)
       ;; Layer 2: deterministic buffer name
       (let ((named (get-buffer det-name)))
         (when (and (forge-cp-ui--ghostel-live-p named)
                    (forge-cp-ui--ghostel-role-matches-p named role))
           named))
       ;; Layer 3 (shell only): any non-agent ghostel buffer inside wt-path
       (when (eq role 'shell)
         (cl-find-if
          (lambda (b)
            (and (forge-cp-ui--ghostel-live-p b)
                 (forge-cp-ui--ghostel-role-matches-p b 'shell)
                 (let ((dir (forge-cp-ui--truename-dir
                             (buffer-local-value 'default-directory b))))
                   (and dir (string-prefix-p target-true dir)))))
          bufs))))))

(defun forge-cp-ui-agent-status (buf)
  "Compute live status symbol for agent `ghostel' buffer BUF.
Returns `'waiting', `'running', `'active', or `'idle'."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((now (float-time))
            (window (max 1 (or forge-cp-agent-active-window-seconds 4))))
        (cond
         ((eq forge-cp-agent-state 'waiting) 'waiting)
         ((and (numberp forge-cp-agent-last-activity)
               (> forge-cp-agent-last-activity 0.0)
               (< (- now forge-cp-agent-last-activity) window))
          'running)
         ((bound-and-true-p ghostel--command-running) 'active)
         (t 'idle))))))

(defun forge-cp-ui--schedule-badge-rerender (&optional delay)
  "Schedule a lightweight cached re-render of `*forge-control-plane*'."
  (when-let* ((cp-buf (get-buffer forge-cp-buffer-name)))
    (when (and (buffer-live-p cp-buf) (get-buffer-window cp-buf t))
      (unless (and (timerp forge-cp-ui--activity-render-timer)
                   (memq forge-cp-ui--activity-render-timer timer-list))
        (setq forge-cp-ui--activity-render-timer
              (run-at-time
               (or delay 0.5) nil
               (lambda ()
                 (setq forge-cp-ui--activity-render-timer nil)
                 (when-let* ((b (get-buffer forge-cp-buffer-name)))
                   (when (and (buffer-live-p b)
                              (get-buffer-window b t)
                              (functionp forge-cp-pane-rerender-fn))
                     (funcall forge-cp-pane-rerender-fn))))))))))

(defun forge-cp-ui--schedule-idle-recheck ()
  "Schedule a re-render after the active window to decay `[agent:run]'."
  (when (timerp forge-cp-ui--idle-recheck-timer)
    (cancel-timer forge-cp-ui--idle-recheck-timer))
  (let ((wait (+ 0.5 (max 1 (or forge-cp-agent-active-window-seconds 4)))))
    (setq forge-cp-ui--idle-recheck-timer
          (run-at-time
           wait nil
           (lambda ()
             (setq forge-cp-ui--idle-recheck-timer nil)
             (forge-cp-ui--schedule-badge-rerender 0.05))))))

(defun forge-cp-ui--on-ghostel-command-start (buf)
  "Mark agent BUF active on OSC 133 command start."
  (when (and (buffer-live-p buf)
             (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent))
    (with-current-buffer buf
      (setq-local forge-cp-agent-state 'idle
                  forge-cp-agent-last-activity (float-time)))
    (forge-cp-ui--schedule-badge-rerender 0.2)
    (forge-cp-ui--schedule-idle-recheck)
    (run-hooks 'forge-cp-ui-state-change-hook)))

(defun forge-cp-ui--on-ghostel-command-finish (buf _exit-code)
  "Mark unselected agent BUF as `'waiting' on OSC 133 command finish."
  (when (and (buffer-live-p buf)
             (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent))
    (unless (eq (window-buffer (selected-window)) buf)
      (with-current-buffer buf
        (setq-local forge-cp-agent-state 'waiting)))
    (forge-cp-ui--schedule-badge-rerender 0.1)
    (run-hooks 'forge-cp-ui-state-change-hook)))

(defun forge-cp-ui--on-ghostel-exit (_buf _status)
  "Refresh `*forge-control-plane*' badges when a managed `ghostel' exits."
  (forge-cp-ui--schedule-badge-rerender 0.1)
  (run-hooks 'forge-cp-ui-state-change-hook))

(defun forge-cp-ui--on-ghostel-notification (&rest _)
  "Mark unselected agent buffer as `'waiting' on OSC 9 / OSC 777 notification."
  (let ((buf (current-buffer)))
    (when (and (buffer-live-p buf)
               (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent)
               (not (eq (window-buffer (selected-window)) buf)))
      (setq-local forge-cp-agent-state 'waiting)
      (forge-cp-ui--schedule-badge-rerender 0.1)
      (run-hooks 'forge-cp-ui-state-change-hook))))

(defun forge-cp-ui--on-ghostel-redraw (buf &optional _force)
  "Track recent PTY output activity in managed agent `ghostel' buffers."
  (when (and (buffer-live-p buf)
             (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent))
    (let* ((now (float-time))
           (prev (buffer-local-value 'forge-cp-agent-last-activity buf))
           (window (max 1 (or forge-cp-agent-active-window-seconds 4)))
           (was-idle (>= (- now (or prev 0.0)) window)))
      (with-current-buffer buf
        (setq-local forge-cp-agent-last-activity now))
      (when was-idle
        (forge-cp-ui--schedule-badge-rerender 0.3))
      (forge-cp-ui--schedule-idle-recheck))))

(defun forge-cp-ui-clear-waiting-on-focus (&optional _frame)
  "Clear `'waiting' badge when user focuses a managed agent buffer."
  (let ((buf (window-buffer (selected-window))))
    (when (and (buffer-live-p buf)
               (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent)
               (eq (buffer-local-value 'forge-cp-agent-state buf) 'waiting))
      (with-current-buffer buf
        (setq-local forge-cp-agent-state 'idle))
      (forge-cp-ui--schedule-badge-rerender 0.05)
      (run-hooks 'forge-cp-ui-state-change-hook))))

(defun forge-cp-ui--install-ghostel-hooks ()
  "Wire `ghostel' command, notification, redraw, and exit hooks for radar."
  (add-hook 'ghostel-command-start-functions #'forge-cp-ui--on-ghostel-command-start)
  (add-hook 'ghostel-command-finish-functions #'forge-cp-ui--on-ghostel-command-finish)
  (add-hook 'ghostel-exit-functions #'forge-cp-ui--on-ghostel-exit)
  (advice-add 'ghostel--handle-notification :after #'forge-cp-ui--on-ghostel-notification)
  (advice-add 'ghostel--redraw-now :after #'forge-cp-ui--on-ghostel-redraw))

(with-eval-after-load 'ghostel
  (forge-cp-ui--install-ghostel-hooks))

(defun forge-cp-ui--resolve-agent-command (cmd-str)
  "Resolve executable path in CMD-STR, checking user CLI directories as fallback."
  (let* ((trimmed (string-trim (or cmd-str "")))
         (parts (split-string-and-unquote trimmed))
         (exe (car parts))
         (rest (cdr parts))
         (resolved
          (when exe
            (or (executable-find exe)
                (cl-find-if
                 #'file-executable-p
                 (mapcar (lambda (dir) (expand-file-name exe dir))
                         '("~/.opencode/bin"
                           "~/.local/bin"
                           "~/.cargo/bin"
                           "~/.npm-global/bin"
                           "/snap/bin"
                           "/usr/local/bin")))))))
    (if resolved
        (mapconcat #'shell-quote-argument (cons resolved rest) " ")
      trimmed)))

;;;; Hidden-Until-Needed Reusable Right Split

(defun forge-cp-pane--magit-buffer-p (buf)
  "Return non-nil when BUF is a Magit-derived buffer.
Magit owns its own `q' quit path (`magit-mode-bury-buffer'), so the
forge-cp quit minor mode must not shadow it."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (or (ignore-errors (derived-mode-p 'magit-mode))
          (string-prefix-p "magit-" (symbol-name major-mode))))))

;; Declared before `forge-cp-pane--fallback-quit' dynamically binds it;
;; `define-minor-mode' defines it (buffer-local) further below.
(defvar forge-cp-pane-quit-mode)

(defun forge-cp-pane--fallback-quit ()
  "Run the `q' command that would apply without `forge-cp-pane-quit-mode'.
`forge-cp-pane-quit' is bound buffer-locally on right-pane buffers, so when
one of those buffers is also shown in an unrelated window we must not
hijack its normal `q' (e.g. `self-insert-command' in a file buffer).
Defer to whatever `q' resolves to with the quit minor mode inactive."
  (let ((forge-cp-pane-quit-mode nil)
        (last-command-event ?q))
    (let ((cmd (key-binding (kbd "q"))))
      (cond
       ;; The Inspector also binds `q' to us in its major/Evil maps; avoid
       ;; recursing into ourselves outside the right pane.
       ((or (null cmd) (eq cmd #'forge-cp-pane-quit))
        (quit-window))
       ((commandp cmd)
        (call-interactively cmd))
       (t
        (quit-window))))))

(defun forge-cp-pane-quit ()
  "Close the forge-cp right-pane window, leaving a single board window.
Plain `quit-window' cannot be relied on for the reusable right split:
because the split was created from `*forge-control-plane*', the board is
the window's previous buffer, so `quit-window' restores the board into the
right pane (two board windows).  This command deletes the split explicitly,
buries the pane's buffer (as `quit-window' would), and refocuses the board.
Outside a forge-cp right pane it defers to `forge-cp-pane--fallback-quit',
so other windows showing the same buffer keep their normal `q' behaviour."
  (interactive)
  (let ((win (selected-window)))
    (if (and (window-live-p win)
             (window-parameter win 'forge-cp-right-pane))
        (let ((pane-buf (window-buffer win)))
          (when (and (window-live-p win)
                     (> (length (window-list nil 'no-minibuf)) 1))
            (delete-window win))
          (when (buffer-live-p pane-buf)
            (bury-buffer pane-buf))
          (let ((board-win (get-buffer-window forge-cp-buffer-name)))
            (when (window-live-p board-win)
              (select-window board-win))))
      (forge-cp-pane--fallback-quit))))

(defvar forge-cp-pane-quit-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "q") #'forge-cp-pane-quit)
    map)
  "Keymap for `forge-cp-pane-quit-mode'.")

(define-minor-mode forge-cp-pane-quit-mode
  "Buffer-local mode binding `q' to close the forge-cp right pane.
Enabled by `forge-cp--display-in-right-pane' on non-Magit buffers shown in
the reusable right split, so `q' always closes the split instead of letting
`quit-window' restore `*forge-control-plane*' into it."
  :lighter nil
  :keymap forge-cp-pane-quit-mode-map)

(defun forge-cp-pane--refresh-badges ()
  "Immediately re-render the board so `[term]'/`[agent:...]' badges update."
  (when (functionp forge-cp-pane-rerender-fn)
    (funcall forge-cp-pane-rerender-fn)))

(defun forge-cp-ui--ghostel-badge-buffer (wt-path &optional repo role)
  "Return the live, non-hidden `ghostel' buffer for WT-PATH/REPO/ROLE.
Board badges use this instead of `forge-cp-ui-find-ghostel-buffer': hiding a
shell/agent deletes the pane but keeps the process alive for the next toggle,
so a hidden buffer must not keep showing `[term]'/`[agent:...]' badges."
  (let ((buf (forge-cp-ui-find-ghostel-buffer wt-path repo role)))
    (and buf
         (not (buffer-local-value 'forge-cp-ghostel-hidden buf))
         buf)))

(defun forge-cp-ui--register-workspace-buffer (buf)
  "Register BUF with Doom's active `persp-mode' workspace if available."
  (when (and (buffer-live-p buf) (fboundp 'persp-add-buffer))
    (ignore-errors (persp-add-buffer buf))))

(defun forge-cp-ui--find-right-pane ()
  "Return the live right-pane window in the current frame, or nil.
Never returns a window currently displaying `*forge-control-plane*'."
  (let ((cp-buf (get-buffer forge-cp-buffer-name)))
    (cl-find-if (lambda (w)
                  (and (window-parameter w 'forge-cp-right-pane)
                       (not (eq (window-buffer w) cp-buf))))
                (window-list nil 'no-minibuf))))

(defun forge-cp-ui--ensure-right-pane ()
  "Return the reusable right-pane window, creating a ~50% right split if needed."
  (or (forge-cp-ui--find-right-pane)
      (let* ((cp-win (or (get-buffer-window forge-cp-buffer-name)
                         (selected-window)))
             (new-win
              (with-selected-window cp-win
                (if (>= (frame-width) 130)
                    (split-window-right)
                  (split-window-below)))))
        (set-window-parameter new-win 'forge-cp-right-pane t)
        new-win)))

(defun forge-cp--display-in-right-pane (buffer)
  "Display BUFFER in the reusable right split and return that window.
Configures `quit-restore' and `magit-dedicated' so pressing `q' in Magit
closes the right split back to full width and refocuses `*forge-control-plane*'
without killing background `ghostel' buffers.  The window's previous-buffer
list is cleared so `quit-window' (and Magit's quit) delete the split rather
than restoring the board into it; non-Magit buffers additionally get a
buffer-local `q' bound to `forge-cp-pane-quit'."
  (let ((cp-win (get-buffer-window forge-cp-buffer-name))
        (win (forge-cp-ui--ensure-right-pane)))
    (set-window-buffer win buffer)
    ;; The split inherits the board as its previous buffer.  Leaving it in
    ;; `window-prev-buffers' makes `quit-window' restore the board into the
    ;; right pane (duplicate board windows), so clear it and let the window
    ;; be deleted on quit instead.
    (set-window-prev-buffers win nil)
    (set-window-next-buffers win nil)
    (set-window-parameter win 'quit-restore (list 'window 'window cp-win buffer))
    (set-window-parameter win 'magit-dedicated t)
    ;; Give non-Magit buffers (diff, CI log, file, Dired, Inspector) an
    ;; explicit forge-cp `q'.  Magit keeps its own `q' quit path.
    (unless (forge-cp-pane--magit-buffer-p buffer)
      (with-current-buffer buffer
        (forge-cp-pane-quit-mode 1)))
    (forge-cp-ui--register-workspace-buffer buffer)
    (select-window win)
    win))

(defun forge-cp-ui--open-or-toggle-ghostel (wt-path repo &optional no-toggle)
  "Open or toggle a regular shell `ghostel' for WT-PATH in the right split.
When NO-TOGGLE is non-nil, focus the existing terminal instead of hiding it."
  (unless (and (stringp wt-path) (file-directory-p wt-path))
    (user-error "Worktree directory does not exist: %s" wt-path))
  (let* ((existing (forge-cp-ui-find-ghostel-buffer wt-path repo 'shell))
         (right-win (forge-cp-ui--find-right-pane)))
    (if (and (not no-toggle)
             existing right-win (eq (window-buffer right-win) existing))
        ;; Toggle off: hide right split while keeping ghostel process alive.
        (progn
          (when (buffer-live-p existing)
            (with-current-buffer existing
              (setq-local forge-cp-ghostel-hidden t)))
          (delete-window right-win)
          (forge-cp-pane--refresh-badges))
      (let ((win (forge-cp-ui--ensure-right-pane))
            (det-name (forge-cp-ui--ghostel-buffer-name wt-path repo 'shell))
            (target-true (forge-cp-ui--truename-dir wt-path)))
        (set-window-parameter win 'magit-dedicated nil)
        (if existing
            (progn
              (with-current-buffer existing
                (setq-local forge-cp-worktree-path-stamp target-true)
                (setq-local forge-cp-ghostel-role 'shell)
                (setq-local forge-cp-ghostel-hidden nil))
              (set-window-buffer win existing)
              (forge-cp-ui--register-workspace-buffer existing)
              (select-window win))
          ;; Clean up any dead ghostel buffer sharing the deterministic name.
          (let ((stale (get-buffer det-name)))
            (when (and stale (not (forge-cp-ui--ghostel-live-p stale)))
              (kill-buffer stale)))
          (require 'ghostel)
          (select-window win)
          (let ((default-directory (file-name-as-directory (expand-file-name wt-path)))
                (ghostel-buffer-name det-name)
                (ghostel-buffer-name-function nil))
            (let ((buf (ghostel)))
              (when (buffer-live-p buf)
                (with-current-buffer buf
                  (setq-local forge-cp-worktree-path-stamp target-true)
                  (setq-local forge-cp-ghostel-role 'shell)
                  (setq-local forge-cp-ghostel-hidden nil))
                (forge-cp-ui--register-workspace-buffer buf)))))
        ;; Re-render cached view so `[term]' indicator updates immediately.
        (when (functionp forge-cp-pane-rerender-fn)
          (funcall forge-cp-pane-rerender-fn))))))

(defun forge-cp-ui--prompt-agent-command ()
  "Prompt user for an agent CLI from `forge-cp-agent-commands'.
Returns `(LABEL . COMMAND-STRING)'."
  (let* ((labels (mapcar #'car forge-cp-agent-commands))
         (choice (completing-read "Agent command: " labels nil nil nil nil (car labels)))
         (trimmed (string-trim choice)))
    (when (string-empty-p trimmed)
      (user-error "No agent command selected"))
    (if-let* ((entry (assoc trimmed forge-cp-agent-commands)))
        entry
      (cons (file-name-nondirectory (car (split-string-and-unquote trimmed)))
            trimmed))))

(defun forge-cp-ui--open-or-toggle-agent (wt-path repo &optional force-new ticket on-start)
  "Open or toggle a dedicated coding-agent `ghostel' buffer for WT-PATH.
Completely separate from the regular `t' shell buffer.
With non-nil FORCE-NEW, prompt to launch a fresh agent session.
When TICKET is provided and a fresh session starts, invokes ON-START (or
`forge-cp-pane-on-agent-start-fn') with TICKET."
  (unless (and (stringp wt-path) (file-directory-p wt-path))
    (user-error "Worktree directory does not exist: %s" wt-path))
  (let* ((existing (forge-cp-ui-find-ghostel-buffer wt-path repo 'agent))
         (right-win (forge-cp-ui--find-right-pane)))
    (cond
     ((and (not force-new)
           existing right-win (eq (window-buffer right-win) existing))
      ;; Toggle off: hide right split while keeping agent running.
      (progn
        (when (buffer-live-p existing)
          (with-current-buffer existing
            (setq-local forge-cp-ghostel-hidden t)))
        (delete-window right-win)
        (forge-cp-pane--refresh-badges)))
     ((and (not force-new) existing)
      (let ((win (forge-cp-ui--ensure-right-pane))
            (target-true (forge-cp-ui--truename-dir wt-path)))
        (set-window-parameter win 'magit-dedicated nil)
        (with-current-buffer existing
          (setq-local forge-cp-worktree-path-stamp target-true)
          (setq-local forge-cp-ghostel-role 'agent)
          (setq-local forge-cp-ghostel-hidden nil)
          (setq-local forge-cp-agent-state 'idle))
        (set-window-buffer win existing)
        (forge-cp-ui--register-workspace-buffer existing)
        (select-window win)
        (forge-cp-ui--schedule-badge-rerender 0.05)))
     (t
      (let* ((spec (forge-cp-ui--prompt-agent-command))
             (label (car spec))
             (cmd (forge-cp-ui--resolve-agent-command (cdr spec)))
             (win (forge-cp-ui--ensure-right-pane))
             (det-name (forge-cp-ui--ghostel-buffer-name wt-path repo 'agent))
             (target-true (forge-cp-ui--truename-dir wt-path)))
        (when (and existing force-new)
          (unless (y-or-n-p (format "Kill existing agent buffer %s and restart? "
                                    (buffer-name existing)))
            (user-error "Kept existing agent buffer"))
          (let ((kill-buffer-query-functions nil))
            (kill-buffer existing)))
        (let ((stale (get-buffer det-name)))
          (when (and stale (not (forge-cp-ui--ghostel-live-p stale)))
            (kill-buffer stale)))
        (set-window-parameter win 'magit-dedicated nil)
        (require 'ghostel)
        (select-window win)
        (let ((default-directory (file-name-as-directory (expand-file-name wt-path)))
              (ghostel-buffer-name det-name)
              (ghostel-buffer-name-function nil))
          (let ((buf (ghostel)))
            (when (buffer-live-p buf)
              (with-current-buffer buf
                (setq-local forge-cp-worktree-path-stamp target-true)
                (setq-local forge-cp-ghostel-role 'agent)
                (setq-local forge-cp-ghostel-hidden nil)
                (setq-local forge-cp-agent-label label)
                (setq-local forge-cp-agent-state 'idle)
                (setq-local forge-cp-agent-last-activity (float-time)))
              (forge-cp-ui--register-workspace-buffer buf)
              ;; Launch bare agent CLI cleanly after shell initializes.
              (run-at-time
               0.15 nil
               (lambda ()
                 (when (forge-cp-ui--ghostel-live-p buf)
                   (with-current-buffer buf
                     (ghostel-send-string (concat cmd "\r")))))))))
        (when (functionp forge-cp-pane-rerender-fn)
          (funcall forge-cp-pane-rerender-fn))
        (when ticket
          (let ((cb (or on-start forge-cp-pane-on-agent-start-fn)))
            (when (functionp cb)
              (funcall cb ticket)))))))))

(provide 'forge-cp-pane)
;;; forge-cp-pane.el ends here
