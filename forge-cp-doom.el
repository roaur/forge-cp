;;; forge-cp-doom.el --- Doom Emacs ergonomics, modeline, dashboard & Embark -*- lexical-binding: t; -*-

;; Author: Roman Auriti
;; Keywords: git, tools, vc

;;; Commentary:
;; Optional Doom Emacs and completion-ecosystem integrations for `forge-cp':
;; - Global modeline attention radar (`forge-cp-modeline-mode' +
;;   `doom-modeline' segment), event-driven with zero polling timers.
;; - Doom splash-screen / dashboard integration (`forge-cp-dashboard-setup`).
;; - Rich completion annotations (`marginalia' + standard `annotation-function')
;;   and `embark' action map (`forge-cp-embark-issue-map') for issue pickers.
;; - Per-Story dedicated `persp-mode' workspace jump (`W`).
;;
;; All external packages (`doom-modeline', `+dashboard', `+doom-dashboard',
;; `marginalia', `embark', `persp-mode', `nerd-icons') are strictly
;; feature-guarded so `forge-cp' byte-compiles and runs in vanilla Emacs.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'forge-cp-core)
(require 'forge-cp-agy-state)
(require 'forge-cp-triage)
(require 'forge-cp-ui)

;;;; External Declarations

(defvar global-mode-string)
(defvar doom-modeline--fn-alist)
(defvar +dashboard-menu-sections)
(defvar +dashboard-functions)
(defvar +doom-dashboard-menu-sections)
(defvar +doom-dashboard-functions)
(defvar marginalia-annotators)
(defvar marginalia-align)
(defvar marginalia-align-offset)
(defvar marginalia--cand-width-step)
(defvar embark-keymap-alist)
(defvar embark-general-map)
(defvar persp-mode)
(defvar forge-cp-agy--create-new-label)

(declare-function file-notify-add-watch "filenotify" (file flags callback))
(declare-function file-notify-rm-watch "filenotify" (descriptor))
(declare-function nerd-icons-octicon "nerd-icons" (icon-name &rest args))
(declare-function all-the-icons-octicon "all-the-icons" (icon-name &rest args))
(declare-function +dashboard-insert "dashboard" (&rest lines))
(declare-function +doom-dashboard-insert "doom-dashboard" (&rest lines))
(declare-function marginalia--fields "marginalia" (&rest fields))
(declare-function +workspace-exists-p "workspaces" (name))
(declare-function +workspace-switch "workspaces" (name &optional auto-create-p))
(declare-function +workspace/display "workspaces" ())
(declare-function persp-add-buffer "persp-mode" (buff-or-buffs &optional perspective switchorno))
(declare-function magit-status-setup-buffer "magit-status" (directory))
(declare-function forge-control-plane "forge-cp" ())
(declare-function forge-cp-inspect--show-target "forge-cp-inspect" (kind target parent-ticket select-pane-p))
(declare-function forge-cp-agy--open-dispatch-menu "forge-cp-agy" (ticket &optional cr))
(declare-function forge-cp-agy-refine-ticket "forge-cp-agy" (ticket))
(declare-function forge-cp-ui-next-attention "forge-cp-commands" ())
(declare-function forge-cp-ui-new-worktree "forge-cp-commands" ())

;;;; Callback Hooks for Cross-Module Access

(defvar forge-cp-doom-tickets-fn nil
  "Optional callback `()' returning assembled `forge-cp-ticket' list from cache.")

(defvar forge-cp-doom-board-tickets-fn nil
  "Optional callback `()' returning raw cached Project v2 board tickets.")

(defvar forge-cp-doom-worktrees-fn nil
  "Optional callback `()' returning cached `forge-cp-worktree' structs.")

;;;; Global Modeline Attention Radar

(defvar forge-cp-doom--attention-summary
  '(:total 0 :waiting 0 :ci-fail 0 :other 0 :todo 0 :active 0)
  "Cached attention/status summary plist for modeline and dashboard widgets.")

(defvar forge-cp-doom--modeline-cache ""
  "Pre-rendered modeline string updated strictly on state transitions.")

(defvar forge-cp-doom--state-watch nil
  "Active `file-notify' watch descriptor for `forge-cp-antigravity-state-dir'.")

(defvar forge-cp-doom--watch-debounce-timer nil
  "Debounce timer coalescing Antigravity hook directory notifications.")

(defun forge-cp-doom--current-tickets ()
  "Return the best available list of `forge-cp-ticket' structs without I/O."
  (or (when-let* ((buf (get-buffer forge-cp-buffer-name)))
        (when (buffer-live-p buf)
          (buffer-local-value 'forge-cp-ui--tickets buf)))
      (when (functionp forge-cp-doom-tickets-fn)
        (funcall forge-cp-doom-tickets-fn))))

(defun forge-cp-doom--current-worktrees ()
  "Return the best available list of cached `forge-cp-worktree' structs."
  (or (when-let* ((buf (get-buffer forge-cp-buffer-name)))
        (when (buffer-live-p buf)
          (buffer-local-value 'forge-cp-ui--cached-worktrees buf)))
      (when (functionp forge-cp-doom-worktrees-fn)
        (funcall forge-cp-doom-worktrees-fn))))

(defun forge-cp-doom--count-orphan-waiting-agents (seen-wt-keys)
  "Count waiting `ghostel' and Antigravity alerts absent from SEEN-WT-KEYS."
  (let ((waiting 0))
    (dolist (buf (buffer-list))
      (when (and (forge-cp-ui--ghostel-live-p buf)
                 (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent)
                 (eq (forge-cp-ui-agent-status buf) 'waiting))
        (let* ((stamp (or (buffer-local-value 'forge-cp-worktree-path-stamp buf)
                          (buffer-local-value 'default-directory buf)))
               (key (forge-cp-agy-state--normalize-path-key stamp)))
          (unless (and key (gethash key seen-wt-keys))
            (when key (puthash key t seen-wt-keys))
            (setq waiting (1+ waiting))))))
    (dolist (entry forge-cp-agy-state--states)
      (let* ((ws-key (car entry))
             (info (cdr entry))
             (status (plist-get info :status))
             (conv-id (plist-get info :conversation-id))
             (updated-at (or (plist-get info :updated-at) 0.0))
             (acked-at (and conv-id (gethash conv-id forge-cp-agy-state--acked))))
        (when (and (memq status '(waiting error))
                   (not (and acked-at (>= acked-at updated-at)))
                   (not (gethash ws-key seen-wt-keys)))
          (puthash ws-key t seen-wt-keys)
          (setq waiting (1+ waiting)))))
    waiting))

(defun forge-cp-doom-compute-attention-summary (&optional tickets)
  "Compute attention and status summary plist from TICKETS and live agent state.
Keys: `:total', `:waiting', `:ci-fail', `:other', `:todo', `:active'."
  (let* ((tkts (or tickets (forge-cp-doom--current-tickets)))
         (waiting 0)
         (ci-fail 0)
         (other 0)
         (active 0)
         (seen-wt-keys (make-hash-table :test 'equal))
         (todo-count
          (or (when-let* ((buf (get-buffer forge-cp-buffer-name)))
                (when (buffer-live-p buf)
                  (plist-get (buffer-local-value 'forge-cp-ui--meta buf) :todo-count)))
              (when (functionp forge-cp-doom-board-tickets-fn)
                (cl-count-if #'forge-cp-ticket-todo-p
                             (funcall forge-cp-doom-board-tickets-fn)))
              (cl-count-if #'forge-cp-ticket-todo-p tkts))))
    (dolist (tkt tkts)
      (dolist (cr (forge-cp-ticket-crs tkt))
        (when-let* ((wt (forge-cp-cr-worktree cr))
                    (wt-path (forge-cp-worktree-path wt))
                    (key (forge-cp-agy-state--normalize-path-key wt-path)))
          (puthash key t seen-wt-keys))
        (when (forge-cp-ui--cr-active-work-p cr)
          (setq active (1+ active)))
        (when-let* ((reason (forge-cp-ui--cr-attention-reason cr)))
          (cond
           ((or (string-suffix-p "waiting" reason)
                (string-prefix-p "Antigravity" reason))
            (setq waiting (1+ waiting)))
           ((eq (forge-cp-cr-ci-status cr) 'fail)
            (setq ci-fail (1+ ci-fail)))
           (t
            (setq other (1+ other)))))))
    (setq waiting (+ waiting (forge-cp-doom--count-orphan-waiting-agents seen-wt-keys)))
    (list :total (+ waiting ci-fail other)
          :waiting waiting
          :ci-fail ci-fail
          :other other
          :todo (or todo-count 0)
          :active active)))

;;;###autoload
(defun forge-cp-jump-to-attention ()
  "Open `*forge-control-plane*' and jump to the next item needing attention."
  (interactive)
  (require 'forge-cp)
  (forge-control-plane)
  (when-let* ((buf (get-buffer forge-cp-buffer-name)))
    (with-current-buffer buf
      (forge-cp-ui-next-attention))))

(defvar forge-cp-doom--modeline-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'forge-cp-jump-to-attention)
    (define-key map [header-line mouse-1] #'forge-cp-jump-to-attention)
    map)
  "Keymap on the `forge-cp' global modeline attention badge.")

(defun forge-cp-doom-format-modeline-badge (&optional summary)
  "Render the compact modeline attention badge string from SUMMARY plist."
  (let* ((s (or summary forge-cp-doom--attention-summary))
         (total (or (plist-get s :total) 0))
         (waiting (or (plist-get s :waiting) 0))
         (ci-fail (or (plist-get s :ci-fail) 0))
         (other (or (plist-get s :other) 0)))
    (cond
     ((<= total 0)
      (if forge-cp-modeline-show-when-clear
          (propertize " [forge-cp ✓]"
                      'face 'forge-cp-ci-pass
                      'mouse-face 'mode-line-highlight
                      'help-echo "forge-cp: all clear (click to open Control Plane)"
                      'local-map forge-cp-doom--modeline-map)
        ""))
     (t
      (let* ((parts (delq nil
                          (list (when (> waiting 0) (format "%dw" waiting))
                                (when (> ci-fail 0) (format "%d✗" ci-fail))
                                (when (> other 0) (format "%d!" other)))))
             (detail (if (or (> (length parts) 1)
                             (and (= (length parts) 1) (or (> waiting 0) (> ci-fail 0))))
                         (concat ": " (string-join parts " "))
                       ""))
             (label (format " [forge-cp ⚠%d%s]" total detail))
             (face (cond
                    ((> waiting 0) 'forge-cp-agent-wait)
                    ((> ci-fail 0) 'forge-cp-ci-fail)
                    (t 'forge-cp-ci-running)))
             (tip-parts (delq nil
                              (list (when (> waiting 0) (format "%d agent waiting" waiting))
                                    (when (> ci-fail 0) (format "%d CI failing" ci-fail))
                                    (when (> other 0) (format "%d review/conflict" other)))))
             (tip (format "forge-cp: %s — click or %s to jump"
                          (string-join tip-parts ", ")
                          forge-cp-dashboard-key)))
        (propertize label
                    'face face
                    'mouse-face 'mode-line-highlight
                    'help-echo tip
                    'local-map forge-cp-doom--modeline-map))))))

(defun forge-cp-doom-modeline-string ()
  "Return the cached global modeline attention badge in O(1) time."
  forge-cp-doom--modeline-cache)

(defun doom-modeline-segment--forge-cp ()
  "Doom-modeline segment displaying the `forge-cp' attention radar."
  (when (or (bound-and-true-p forge-cp-modeline-mode)
            forge-cp-modeline-show-when-clear
            (> (or (plist-get forge-cp-doom--attention-summary :total) 0) 0))
    (forge-cp-doom-modeline-string)))

(with-eval-after-load 'doom-modeline
  (when (boundp 'doom-modeline--fn-alist)
    (add-to-list 'doom-modeline--fn-alist
                 '(forge-cp . doom-modeline-segment--forge-cp))))

(defvar forge-cp-doom--refreshing-indicators nil
  "Non-nil while `forge-cp-doom-refresh-indicators' is executing.")

(defun forge-cp-doom-refresh-indicators (&optional poll-agy-p)
  "Recompute `forge-cp' modeline attention cache and trigger redraw if changed.
When POLL-AGY-P is non-nil, polls Antigravity state files once (triggered by
`file-notify' or frame focus, never a periodic timer)."
  (unless forge-cp-doom--refreshing-indicators
    (let ((forge-cp-doom--refreshing-indicators t))
      (when poll-agy-p
        (forge-cp-agy-state-poll))
      (let* ((summary (forge-cp-doom-compute-attention-summary))
             (badge (forge-cp-doom-format-modeline-badge summary))
             (changed (not (equal badge forge-cp-doom--modeline-cache))))
        (setq forge-cp-doom--attention-summary summary
              forge-cp-doom--modeline-cache badge)
        (when changed
          (force-mode-line-update t))
        summary))))

(defun forge-cp-doom--on-ui-state-change ()
  "Update global modeline radar after UI render or agent state change."
  (forge-cp-doom-refresh-indicators nil))

(defun forge-cp-doom--on-focus-change ()
  "Refresh modeline attention badge when Emacs regains window focus."
  (when (frame-focus-state)
    (forge-cp-doom-refresh-indicators t)))

(defun forge-cp-doom--on-state-file-notify (_event)
  "Coalesce `file-notify' events in `forge-cp-antigravity-state-dir'."
  (unless (and (timerp forge-cp-doom--watch-debounce-timer)
               (memq forge-cp-doom--watch-debounce-timer timer-list))
    (setq forge-cp-doom--watch-debounce-timer
          (run-at-time
           0.25 nil
           (lambda ()
             (setq forge-cp-doom--watch-debounce-timer nil)
             (forge-cp-doom-refresh-indicators t))))))

(defun forge-cp-doom--start-state-watch ()
  "Install event-driven `file-notify' watch on `forge-cp-antigravity-state-dir'."
  (forge-cp-doom--stop-state-watch)
  (let ((dir (and (stringp forge-cp-antigravity-state-dir)
                  (expand-file-name forge-cp-antigravity-state-dir))))
    (when (and dir
               (file-directory-p dir)
               (not (string-match-p "\\`/mnt/[A-Za-z]/" dir))
               (require 'filenotify nil t)
               (fboundp 'file-notify-add-watch))
      (ignore-errors
        (setq forge-cp-doom--state-watch
              (file-notify-add-watch dir '(change) #'forge-cp-doom--on-state-file-notify))))))

(defun forge-cp-doom--stop-state-watch ()
  "Remove any active `file-notify' watch on the Antigravity state directory."
  (when (timerp forge-cp-doom--watch-debounce-timer)
    (cancel-timer forge-cp-doom--watch-debounce-timer)
    (setq forge-cp-doom--watch-debounce-timer nil))
  (when forge-cp-doom--state-watch
    (when (fboundp 'file-notify-rm-watch)
      (ignore-errors (file-notify-rm-watch forge-cp-doom--state-watch)))
    (setq forge-cp-doom--state-watch nil)))

(defconst forge-cp-doom--global-mode-entry '(:eval (forge-cp-doom-modeline-string))
  "Entry appended to `global-mode-string' when `forge-cp-modeline-mode' is on.")

;;;###autoload
(define-minor-mode forge-cp-modeline-mode
  "Global minor mode displaying live `forge-cp' attention counts in the modeline.
Updates strictly on UI renders, `ghostel' agent events, `file-notify' events,
and frame focus changes — zero periodic polling overhead."
  :global t
  :group 'forge-cp
  (if forge-cp-modeline-mode
      (progn
        (when forge-cp-modeline-use-global-mode-string
          (unless (boundp 'global-mode-string)
            (setq global-mode-string nil))
          (unless (member forge-cp-doom--global-mode-entry global-mode-string)
            (setq global-mode-string
                  (append global-mode-string (list forge-cp-doom--global-mode-entry)))))
        (add-hook 'forge-cp-ui-state-change-hook #'forge-cp-doom--on-ui-state-change)
        (add-hook 'forge-cp-agy-state-change-hook #'forge-cp-doom--on-ui-state-change)
        (add-function :after after-focus-change-function #'forge-cp-doom--on-focus-change)
        (forge-cp-doom--start-state-watch)
        (forge-cp-doom-refresh-indicators t))
    (when (boundp 'global-mode-string)
      (setq global-mode-string
            (delete forge-cp-doom--global-mode-entry global-mode-string)))
    (remove-hook 'forge-cp-ui-state-change-hook #'forge-cp-doom--on-ui-state-change)
    (remove-hook 'forge-cp-agy-state-change-hook #'forge-cp-doom--on-ui-state-change)
    (remove-function after-focus-change-function #'forge-cp-doom--on-focus-change)
    (forge-cp-doom--stop-state-watch)
    (setq forge-cp-doom--modeline-cache "")
    (force-mode-line-update t)))

;;;; Doom Dashboard Integration

(defun forge-cp-doom--dashboard-icon ()
  "Return a `forge-cp' icon string for Doom's splash screen."
  (let ((face (cond ((facep '+dashboard-menu-title) '+dashboard-menu-title)
                    ((facep 'doom-dashboard-menu-title) 'doom-dashboard-menu-title)
                    (t 'forge-cp-ticket-id))))
    (cond
     ((fboundp 'nerd-icons-octicon)
      (nerd-icons-octicon "nf-oct-git_branch" :face face))
     ((fboundp 'all-the-icons-octicon)
      (all-the-icons-octicon "git-branch" :face face))
     (t "*"))))

(defun forge-cp-doom-dashboard-status-string ()
  "Format live cached attention/Todo summary for the Doom dashboard, or nil."
  (let* ((has-data (or (forge-cp-doom--current-tickets)
                       (and (functionp forge-cp-doom-board-tickets-fn)
                            (funcall forge-cp-doom-board-tickets-fn))
                       forge-cp-agy-state--states))
         (s (and has-data (forge-cp-doom-compute-attention-summary)))
         (attn (and s (plist-get s :total)))
         (todo (and s (plist-get s :todo)))
         (active (and s (plist-get s :active))))
    (when s
      (concat
       (propertize "Control Plane: " 'face 'forge-cp-header-meta)
       (if (> attn 0)
           (propertize (format "⚠ %d attn" attn) 'face 'forge-cp-ci-running)
         (propertize "✓ all clear" 'face 'forge-cp-ci-pass))
       (propertize "  ·  " 'face 'forge-cp-header-meta)
       (propertize (format "%d Todo" todo)
                   'face (if (> todo 0) 'forge-cp-ticket-status-active 'forge-cp-header-meta))
       (when (> active 0)
         (concat
          (propertize "  ·  " 'face 'forge-cp-header-meta)
          (propertize (format "%d active" active) 'face 'forge-cp-term-badge)))))))

;;;###autoload
(defun forge-cp-dashboard-widget-status ()
  "Insert live `forge-cp' attention & Todo summary widget on Doom's dashboard."
  (when-let* ((line (forge-cp-doom-dashboard-status-string)))
    (cond
     ((fboundp '+dashboard-insert)
      (+dashboard-insert line ""))
     ((fboundp '+doom-dashboard-insert)
      (+doom-dashboard-insert line ""))
     (t
      (insert "  " line "\n\n")))))

(defun forge-cp-doom--insert-menu-section (sections-var entry position)
  "Idempotently insert ENTRY into SECTIONS-VAR at POSITION.
POSITION may be `top', `bottom', or an integer index."
  (when (boundp sections-var)
    (let* ((existing (symbol-value sections-var))
           (filtered (cl-remove-if (lambda (item) (equal (car item) (car entry)))
                                   existing))
           (pos (cond
                 ((eq position 'bottom) (length filtered))
                 ((integerp position) (max 0 (min position (length filtered))))
                 (t 0)))
           (head (cl-subseq filtered 0 pos))
           (tail (cl-subseq filtered pos)))
      (set sections-var (append head (list entry) tail)))))

(defun forge-cp-doom--insert-dashboard-widget (fns-var widget after-fn)
  "Idempotently add WIDGET to FNS-VAR right after AFTER-FN."
  (when (boundp fns-var)
    (let* ((cur (remq widget (symbol-value fns-var)))
           (idx (cl-position after-fn cur)))
      (set fns-var
           (if idx
               (append (cl-subseq cur 0 (1+ idx))
                       (list widget)
                       (cl-subseq cur (1+ idx)))
             (append cur (list widget)))))))

;;;###autoload
(defun forge-cp-dashboard-setup (&optional position)
  "Register a `forge-cp' button and live status widget on Doom's dashboard.
POSITION may be `top' (default), `bottom', or an integer index.
Supports both Doom v3 (`+dashboard-*') and classic Doom (`+doom-dashboard-*')."
  (interactive)
  (let ((entry `("Git Control Plane"
                 :icon (forge-cp-doom--dashboard-icon)
                 :key ,forge-cp-dashboard-key
                 :action forge-control-plane)))
    (forge-cp-doom--insert-menu-section '+dashboard-menu-sections entry position)
    (forge-cp-doom--insert-menu-section '+doom-dashboard-menu-sections entry position)
    (forge-cp-doom--insert-dashboard-widget
     '+dashboard-functions #'forge-cp-dashboard-widget-status '+dashboard-widget-shortmenu)
    (forge-cp-doom--insert-dashboard-widget
     '+doom-dashboard-functions #'forge-cp-dashboard-widget-status '+doom-dashboard-widget-shortmenu)
    t))

;;;; Vertico + Marginalia + Embark Issue Picker Integration

(defvar forge-cp-doom--issue-candidates (make-hash-table :test 'equal)
  "Map from candidate string to enriched issue metadata plist.
Cleared at the start of each `forge-cp-doom-read-issue' call so Embark actions
can resolve the target even after exiting the minibuffer.")

(defun forge-cp-doom--build-ticket-lookup ()
  "Build hash table of `ticket-id' -> `forge-cp-ticket' from cached tickets."
  (let ((map (make-hash-table :test 'equal)))
    (dolist (tkt (append (when (functionp forge-cp-doom-board-tickets-fn)
                           (funcall forge-cp-doom-board-tickets-fn))
                         (forge-cp-doom--current-tickets)))
      (when-let* ((tid (forge-cp-ticket-id tkt)))
        (unless (gethash tid map)
          (puthash tid tkt map))))
    map))

(defun forge-cp-doom--find-worktree-badge-for-ticket (ticket worktrees)
  "Return `[wt]' or `[wt*]' if TICKET has a checked-out worktree in WORKTREES."
  (or
   (cl-loop for cr in (and ticket (forge-cp-ticket-crs ticket))
            for wt = (forge-cp-cr-worktree cr)
            for p = (and wt (forge-cp-worktree-path wt))
            when (and p (file-directory-p p))
            return (if (forge-cp-worktree-dirty wt) "[wt*]" "[wt]"))
   (when-let* ((tid (and ticket (forge-cp-ticket-id ticket))))
     (cl-loop for wt in worktrees
              for p = (forge-cp-worktree-path wt)
              for br = (forge-cp-worktree-branch wt)
              for r = (forge-cp-worktree-repo wt)
              when (and p br r
                        (equal tid (forge-cp-extract-branch-ticket-id
                                    br r (list ticket))))
              return (if (forge-cp-worktree-dirty wt) "[wt*]" "[wt]")))))

(defun forge-cp-doom-enrich-issue-metadata (ticket &optional board-map worktrees)
  "Return enriched metadata plist for TICKET using BOARD-MAP and WORKTREES."
  (let* ((tid (forge-cp-ticket-id ticket))
         (board-tkt (and tid board-map (gethash tid board-map)))
         (merged-tkt
          (if board-tkt
              (let ((copy (copy-forge-cp-ticket ticket)))
                (when (forge-cp-ticket-board-status board-tkt)
                  (setf (forge-cp-ticket-board-status copy)
                        (forge-cp-ticket-board-status board-tkt)))
                (when (forge-cp-ticket-project-item-id board-tkt)
                  (setf (forge-cp-ticket-project-item-id copy)
                        (forge-cp-ticket-project-item-id board-tkt)))
                (when (and (null (forge-cp-ticket-crs copy))
                           (forge-cp-ticket-crs board-tkt))
                  (setf (forge-cp-ticket-crs copy)
                        (forge-cp-ticket-crs board-tkt)))
                copy)
            ticket))
         (repo (or (forge-cp-ticket-repo merged-tkt) ""))
         (board-status (if board-tkt
                           (or (forge-cp-ticket-board-status board-tkt) "Active")
                         "Off-board"))
         (labels (forge-cp-ticket-labels merged-tkt))
         (wt-badge (forge-cp-doom--find-worktree-badge-for-ticket
                    merged-tkt (or worktrees (forge-cp-doom--current-worktrees)))))
    (list :ticket merged-tkt
          :repo repo
          :board-status board-status
          :labels labels
          :worktree-badge wt-badge)))

(defun forge-cp-doom--normalize-issue-title (title)
  "Collapse whitespace and newlines in issue TITLE for single-line display."
  (replace-regexp-in-string "[ \t\n\r]+" " " (string-trim (or title ""))))

(defun forge-cp-doom--format-issue-id-cell (ticket width)
  "Format TICKET identifier styled by owner/repo/#N and padded to WIDTH."
  (let* ((id (or (forge-cp-ticket-id ticket)
                 (forge-cp-ticket-short-id ticket)
                 ""))
         (repo (forge-cp-ticket-repo ticket))
         (styled
          (if (string-match "\\`\\([^/]+/\\)\\([^#]+\\)\\(#[0-9]+\\)\\'" id)
              (let* ((owner-part (match-string 1 id))
                     (repo-part (match-string 2 id))
                     (num-part (match-string 3 id))
                     (repo-key (or repo (concat owner-part repo-part))))
                (concat
                 (propertize owner-part 'face 'forge-cp-header-meta)
                 (propertize repo-part 'face (forge-cp-ui-repo-face repo-key))
                 (propertize num-part 'face 'forge-cp-ticket-id)))
            (propertize id 'face 'forge-cp-ticket-id))))
    (forge-cp-ui--pad-right styled width)))

(defun forge-cp-doom-format-issue-candidate (ticket &optional id-width title-width)
  "Format TICKET as a clean, bounded completion candidate string.
ID-WIDTH defaults to 24 and TITLE-WIDTH defaults to 64 when omitted."
  (let* ((id-w (or id-width 24))
         (title-w (or title-width 64))
         (id-cell (forge-cp-doom--format-issue-id-cell ticket id-w))
         (raw-title (forge-cp-doom--normalize-issue-title
                     (forge-cp-ticket-title ticket)))
         (title-str (if (> title-w 0)
                        (truncate-string-to-width raw-title title-w nil nil "…")
                      raw-title)))
    (propertize (concat id-cell "  " title-str)
                'forge-cp-ticket ticket)))

(defun forge-cp-doom--compute-issue-picker-layout (metas)
  "Compute adaptive column-width plist for enriched issue METAS."
  (let* ((win (or (active-minibuffer-window)
                  (minibuffer-selected-window)
                  (selected-window)))
         (win-w (max 76 (if (and win (window-live-p win))
                            (window-width win)
                          (frame-width))))
         (max-id 0)
         (max-status 0)
         (max-lbl 0)
         (has-wt nil)
         (max-raw-title 0))
    (dolist (meta metas)
      (let* ((tkt (plist-get meta :ticket))
             (id (or (forge-cp-ticket-id tkt) (forge-cp-ticket-short-id tkt) ""))
             (title (forge-cp-doom--normalize-issue-title (forge-cp-ticket-title tkt)))
             (status (or (plist-get meta :board-status) ""))
             (labels (plist-get meta :labels))
             (lbl-str (if labels (format "[%s]" (string-join labels ", ")) ""))
             (wt (or (plist-get meta :worktree-badge) "")))
        (setq max-id (max max-id (string-width id))
              max-status (max max-status (string-width status))
              max-lbl (max max-lbl (string-width lbl-str))
              max-raw-title (max max-raw-title (string-width title)))
        (unless (string-empty-p wt)
          (setq has-wt t))))
    (let* ((id-w (max 16 (min 30 max-id)))
           (status-w (max 7 (min 14 max-status)))
           (lbl-w (if (> max-lbl 0)
                      (max 8 (min (if (< win-w 90) 18 24) max-lbl))
                    0))
           (wt-w (if has-wt 5 0))
           (ann-w (+ 2 status-w
                     (if (> lbl-w 0) (+ 2 lbl-w) 0)
                     (if (> wt-w 0) (+ 2 wt-w) 0)))
           (step-pad (if (bound-and-true-p marginalia--cand-width-step)
                         marginalia--cand-width-step
                       10))
           (align-off (if (bound-and-true-p marginalia-align-offset)
                          marginalia-align-offset
                        0))
           (avail-cand (- win-w ann-w step-pad align-off 2))
           (title-w (max 20 (min 84 (- avail-cand id-w 2))))
           (max-cand-w (+ id-w 2 (min title-w max-raw-title))))
      (list :id-w id-w
            :title-w title-w
            :status-w status-w
            :lbl-w lbl-w
            :wt-w wt-w
            :ann-col (+ max-cand-w 2)))))

(defun forge-cp-doom--lookup-issue-meta (cand)
  "Resolve enriched issue metadata plist for completion candidate CAND."
  (or (gethash cand forge-cp-doom--issue-candidates)
      (when-let* ((tkt (and (stringp cand)
                            (get-text-property 0 'forge-cp-ticket cand))))
        (forge-cp-doom-enrich-issue-metadata tkt))
      (when (and (stringp cand)
                 (string-match "\\`\\([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+\\)\\>"
                               (string-trim-left cand)))
        (let* ((tid (match-string 1 (string-trim-left cand)))
               (parsed (forge-cp-parse-ticket-id tid))
               (tkt (forge-cp-ticket-create
                     :id tid
                     :short-id (forge-cp-ticket-short-id-from-id tid)
                     :repo (car parsed)
                     :number (cdr parsed)
                     :title (string-trim cand)
                     :url (format "https://github.com/%s/issues/%d"
                                  (car parsed) (cdr parsed))
                     :board-status "Open")))
          (forge-cp-doom-enrich-issue-metadata tkt)))))

(defun forge-cp-doom--format-issue-annotation (meta &optional marginalia-p)
  "Format aligned metadata annotation string for enriched issue META.
When MARGINALIA-P is non-nil, prepend a `marginalia--align' space marker so
Marginalia aligns all candidate columns cleanly."
  (let* ((layout (plist-get meta :layout))
         (status-w (or (plist-get layout :status-w) 12))
         (lbl-w (if layout (plist-get layout :lbl-w) 18))
         (wt-w (if layout (plist-get layout :wt-w) 5))
         (ann-col (plist-get layout :ann-col))
         (status (or (plist-get meta :board-status) ""))
         (labels (plist-get meta :labels))
         (lbl-raw (if labels (format "[%s]" (string-join labels ", ")) ""))
         (wt-badge (or (plist-get meta :worktree-badge) ""))
         (status-face (cond
                       ((member (downcase status) '("todo" "backlog"))
                        'forge-cp-ticket-status-todo)
                       ((string= status "Off-board")
                        'forge-cp-header-meta)
                       ((member (downcase status) '("done" "merged" "closed"))
                        'forge-cp-status-merged)
                       (t 'forge-cp-ticket-status-active)))
         (wt-face (if (string-suffix-p "*]" wt-badge)
                      'forge-cp-local-dirty
                    'forge-cp-ci-pass))
         (right-align-p (and marginalia-p
                             (eq (bound-and-true-p marginalia-align) 'right)))
         (need-wt-pad (or right-align-p (not (string-empty-p wt-badge))))
         (need-lbl-pad (or need-wt-pad (not (string-empty-p lbl-raw))))
         (status-cell (propertize
                       (if need-lbl-pad
                           (forge-cp-ui--pad-right status status-w)
                         (truncate-string-to-width status status-w nil nil "…"))
                       'face status-face))
         (lbl-cell
          (cond
           ((<= lbl-w 0) "")
           (need-wt-pad
            (concat "  "
                    (propertize (forge-cp-ui--pad-right lbl-raw lbl-w)
                                'face 'forge-cp-header-meta)))
           ((not (string-empty-p lbl-raw))
            (concat "  "
                    (propertize (truncate-string-to-width lbl-raw lbl-w nil nil "…")
                                'face 'forge-cp-header-meta)))
           (t "")))
         (wt-cell
          (cond
           ((not (string-empty-p wt-badge))
            (concat "  "
                    (propertize (if right-align-p
                                    (forge-cp-ui--pad-right wt-badge wt-w)
                                  wt-badge)
                                'face wt-face)))
           ((and right-align-p (> wt-w 0))
            (make-string (+ 2 wt-w) ?\s))
           (t "")))
         (body (concat status-cell lbl-cell wt-cell)))
    (unless (string-empty-p body)
      (if marginalia-p
          (concat (propertize " " 'marginalia--align t) "  " body)
        (if ann-col
            (concat (propertize " " 'display `(space :align-to ,ann-col)) body)
          (concat "  " body))))))

(defun forge-cp-doom-issue-annotation (cand)
  "Standard `annotation-function' for `forge-cp-issue' completion candidates."
  (when-let* ((meta (forge-cp-doom--lookup-issue-meta cand)))
    (forge-cp-doom--format-issue-annotation meta nil)))

(defun forge-cp-doom-marginalia-annotate-issue (cand)
  "Marginalia annotator for `forge-cp-issue' candidate CAND.
Displays Project v2 board status, labels, and worktree badge aligned cleanly."
  (when-let* ((meta (forge-cp-doom--lookup-issue-meta cand)))
    (forge-cp-doom--format-issue-annotation meta t)))

(with-eval-after-load 'marginalia
  (when (boundp 'marginalia-annotators)
    (add-to-list 'marginalia-annotators
                 '(forge-cp-issue forge-cp-doom-marginalia-annotate-issue builtin none))))

(defun forge-cp-doom-read-issue (prompt issues &rest opts)
  "Prompt for an issue from ISSUES with `forge-cp-issue' metadata.
Supported OPTS: `:allow-create' (prepend create sentinel), `:allow-freeform'
\(allow non-matching input), `:default'.
Returns `(KIND . VALUE)':
  `(:create . nil)' when the create-new sentinel is picked,
  `(:ticket . TICKET)' when an issue candidate is picked,
  `(:raw . STRING)' when freeform text is entered."
  (clrhash forge-cp-doom--issue-candidates)
  (let* ((allow-create (plist-get opts :allow-create))
         (allow-freeform (plist-get opts :allow-freeform))
         (default (plist-get opts :default))
         (board-map (forge-cp-doom--build-ticket-lookup))
         (worktrees (forge-cp-doom--current-worktrees))
         (metas (mapcar (lambda (tkt)
                          (forge-cp-doom-enrich-issue-metadata tkt board-map worktrees))
                        issues))
         (layout (forge-cp-doom--compute-issue-picker-layout metas))
         (id-w (plist-get layout :id-w))
         (title-w (plist-get layout :title-w))
         (candidates nil))
    (dolist (meta metas)
      (let* ((rich-meta (append meta (list :layout layout)))
             (cand (forge-cp-doom-format-issue-candidate
                    (plist-get rich-meta :ticket) id-w title-w)))
        (puthash cand rich-meta forge-cp-doom--issue-candidates)
        (push cand candidates)))
    (setq candidates (nreverse candidates))
    (when allow-create
      (let ((sentinel (or (and (boundp 'forge-cp-agy--create-new-label)
                               forge-cp-agy--create-new-label)
                          "+ Create new issue...")))
        (setq candidates (cons sentinel candidates))))
    (let* ((table
            (lambda (string pred action)
              (if (eq action 'metadata)
                  `(metadata
                    (category . forge-cp-issue)
                    (display-sort-function . identity)
                    (cycle-sort-function . identity)
                    (annotation-function . forge-cp-doom-issue-annotation))
                (complete-with-action action candidates string pred))))
           (picked (completing-read prompt table nil (not allow-freeform) nil nil default))
           (create-lbl (and allow-create
                            (or (and (boundp 'forge-cp-agy--create-new-label)
                                     forge-cp-agy--create-new-label)
                                "+ Create new issue..."))))
      (cond
       ((and allow-create (equal picked create-lbl))
        (cons :create nil))
       ((gethash picked forge-cp-doom--issue-candidates)
        (cons :ticket (plist-get (gethash picked forge-cp-doom--issue-candidates) :ticket)))
       (t
        (cons :raw picked))))))

;;;; Embark Action Map for Issue Pickers

(defun forge-cp-doom--require-issue-ticket (cand)
  "Resolve `forge-cp-ticket' for Embark candidate CAND, or signal `user-error'."
  (let ((meta (forge-cp-doom--lookup-issue-meta cand)))
    (unless (and meta (plist-get meta :ticket))
      (user-error "No GitHub issue associated with candidate: %s" cand))
    (plist-get meta :ticket)))

(defun forge-cp-embark-inspect-issue (cand)
  "Embark action: open `*forge-cp-inspect*' for issue CAND."
  (interactive "sIssue: ")
  (let ((tkt (forge-cp-doom--require-issue-ticket cand)))
    (require 'forge-cp-inspect)
    (forge-cp-inspect--show-target 'ticket tkt nil t)))

(defun forge-cp-embark-refine-issue (cand)
  "Embark action: dispatch read-only Refine/Spec pass for issue CAND."
  (interactive "sIssue: ")
  (let ((tkt (forge-cp-doom--require-issue-ticket cand)))
    (require 'forge-cp-agy)
    (forge-cp-agy-refine-ticket tkt)))

(defun forge-cp-embark-dispatch-issue (cand)
  "Embark action: open Antigravity dispatch transient for issue CAND."
  (interactive "sIssue: ")
  (let ((tkt (forge-cp-doom--require-issue-ticket cand)))
    (require 'forge-cp-agy)
    (forge-cp-agy--open-dispatch-menu tkt nil)))

(defun forge-cp-embark-move-status (cand)
  "Embark action: move Project v2 Status for issue CAND."
  (interactive "sIssue: ")
  (let ((tkt (forge-cp-doom--require-issue-ticket cand)))
    (forge-cp-triage-prompt-status-for-ticket tkt)))

(defun forge-cp-embark-browse-issue (cand)
  "Embark action: open GitHub URL for issue CAND in browser."
  (interactive "sIssue: ")
  (let* ((tkt (forge-cp-doom--require-issue-ticket cand))
         (url (forge-cp-ticket-url tkt)))
    (if (and (stringp url) (not (string-empty-p url)))
        (browse-url url)
      (user-error "No URL for %s" (or (forge-cp-ticket-id tkt) cand)))))

(defun forge-cp-embark-copy-ref (cand &optional full)
  "Embark action: copy `#N' (or `owner/repo#N' when FULL) to `kill-ring'."
  (interactive "sIssue: \nP")
  (let* ((tkt (forge-cp-doom--require-issue-ticket cand))
         (num (forge-cp-ticket-number tkt))
         (id (forge-cp-ticket-id tkt))
         (ref (cond
               ((and full id) id)
               ((integerp num) (format "#%d" num))
               (id id)
               (t (user-error "No issue number for %s" cand)))))
    (kill-new ref)
    (message "Copied %s" ref)))

(defvar forge-cp-embark-issue-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "i") #'forge-cp-embark-inspect-issue)
    (define-key map (kbd "r") #'forge-cp-embark-refine-issue)
    (define-key map (kbd "a") #'forge-cp-embark-dispatch-issue)
    (define-key map (kbd "A") #'forge-cp-embark-dispatch-issue)
    (define-key map (kbd "s") #'forge-cp-embark-move-status)
    (define-key map (kbd "o") #'forge-cp-embark-browse-issue)
    (define-key map (kbd "y") #'forge-cp-embark-copy-ref)
    map)
  "Embark action keymap for `forge-cp-issue' completion candidates.")

(with-eval-after-load 'embark
  (when (boundp 'embark-general-map)
    (set-keymap-parent forge-cp-embark-issue-map embark-general-map))
  (when (boundp 'embark-keymap-alist)
    (add-to-list 'embark-keymap-alist '(forge-cp-issue forge-cp-embark-issue-map))))

;;;; Per-Story Workspace Jump (W)

(defun forge-cp-doom-worktree-workspace-name (ticket &optional cr)
  "Return dedicated Doom workspace name (`<repo>#<N>') for TICKET and optional CR."
  (let* ((repo (or (and cr (forge-cp-cr-repo cr))
                   (and ticket (forge-cp-ticket-repo ticket))
                   "worktree"))
         (repo-short (forge-cp-ui--repo-short-name repo))
         (tkt-num (and ticket (forge-cp-ticket-number ticket)))
         (cr-num (and cr (forge-cp-cr-number cr)))
         (branch (and cr (forge-cp-cr-branch cr))))
    (cond
     ((integerp tkt-num)
      (format "%s#%d" repo-short tkt-num))
     ((integerp cr-num)
      (format "%s#%d" repo-short cr-num))
     ((and (stringp branch) (not (string-empty-p branch)))
      (format "%s:%s" repo-short (forge-cp-worktree-slug branch)))
     (t repo-short))))

(defun forge-cp-doom--resolve-workspace-cr ()
  "Resolve `(TICKET . CR)' with a checked-out worktree from point in control plane."
  (let ((cr (forge-cp-ui--cr-at-point))
        (tkt (forge-cp-ui--ticket-at-point)))
    (cond
     (cr (cons tkt cr))
     (tkt
      (let ((wt-crs (cl-remove-if-not #'forge-cp-ui--cr-active-work-p
                                      (forge-cp-ticket-crs tkt))))
        (cond
         ((= (length wt-crs) 1)
          (cons tkt (car wt-crs)))
         ((> (length wt-crs) 1)
          (let* ((choices (mapcar (lambda (c)
                                    (cons (or (forge-cp-cr-branch c)
                                              (forge-cp-cr-title c)
                                              "worktree")
                                          c))
                                  wt-crs))
                 (picked (completing-read "Worktree branch: "
                                          (mapcar #'car choices) nil t)))
            (cons tkt (cdr (assoc picked choices)))))
         ((car (forge-cp-ticket-crs tkt))
          (cons tkt (car (forge-cp-ticket-crs tkt))))
         (t (cons tkt nil)))))
     (t (cons nil nil)))))

;;;###autoload
(defun forge-cp-doom-open-worktree-workspace ()
  "Open or switch to a dedicated Doom workspace (`<repo>#<N>') for CR at point.
In vanilla Emacs without `persp-mode', opens the worktree directory in Dired."
  (interactive)
  (let* ((pair (forge-cp-doom--resolve-workspace-cr))
         (tkt (car pair))
         (cr (cdr pair)))
    (unless (or cr tkt)
      (user-error "Move point to a Story or PR / worktree row first"))
    (let* ((wt (and cr (forge-cp-cr-worktree cr)))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (cond
       ((and wt-path (file-directory-p wt-path))
        (when cr (forge-cp-agy-state-ack-for-cr cr))
        (let* ((dir (file-name-as-directory (expand-file-name wt-path)))
               (ws-name (forge-cp-doom-worktree-workspace-name tkt cr))
               (persp-active (and (bound-and-true-p persp-mode)
                                  (fboundp '+workspace-switch))))
          (if persp-active
              (let ((existed (and (fboundp '+workspace-exists-p)
                                  (+workspace-exists-p ws-name))))
                (+workspace-switch ws-name t)
                (let ((buf (if (and (eq forge-cp-worktree-workspace-initial-buffer 'magit-status)
                                    (require 'magit nil t))
                               (magit-status-setup-buffer dir)
                             (dired-noselect dir))))
                  (when (buffer-live-p buf)
                    (when (fboundp 'persp-add-buffer)
                      (ignore-errors (persp-add-buffer buf)))
                    (unless existed
                      (switch-to-buffer buf))))
                (when (fboundp '+workspace/display)
                  (+workspace/display))
                (message "forge-cp: workspace `%s' (%s)" ws-name dir))
            (dired dir)
            (message "forge-cp: opened %s (persp-mode inactive)" dir))))
       ((y-or-n-p (format "No local worktree checked out for %s. Create one now? "
                          (or (and cr (forge-cp-cr-branch cr))
                              (and tkt (forge-cp-ticket-short-id tkt))
                              "this item")))
        (forge-cp-ui-new-worktree))
       (t
        (message "No local worktree for this Story/CR"))))))

;;;; Register UI Callbacks

(setq forge-cp-ui-read-issue-fn #'forge-cp-doom-read-issue)

(provide 'forge-cp-doom)
;;; forge-cp-doom.el ends here
