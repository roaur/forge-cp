;;; forge-cp-inspect.el --- Right-pane Story/PR inspector & review actions -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Context-aware in-Emacs Inspector (`*forge-cp-inspect*') for Stories and Pull
;; Requests / local branches, featuring Markdown rendering, task checklist
;; progress, unresolved review threads with diff hunks, `file:line' navigation,
;; optional follow-cursor preview mode, and Magit-style comment/review compose.

;;; Code:

(require 'cl-lib)
(require 'eieio)
(require 'magit-section)
(require 'subr-x)
(require 'transient)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-github)
(require 'forge-cp-pane)
(require 'forge-cp-compose)
(require 'forge-cp-ui)

;;;; External Declarations

(defvar evil-snipe-disabled-modes)

(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function evil-set-command-property "evil-common" (command &rest properties))
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-snipe-local-mode "evil-snipe" (&optional arg))
(declare-function evil-snipe-override-local-mode "evil-snipe" (&optional arg))
(declare-function vi-tilde-fringe-mode "vi-tilde-fringe" (&optional arg))

;;;; Constants & State

(defconst forge-cp-inspect-buffer-name "*forge-cp-inspect*"
  "Name of the Right-Pane Inspector buffer.")

(defvar forge-cp-inspect--cache (make-hash-table :test 'equal)
  "Tier-2 cache mapping target state keys to fetched Story/PR detail plists.")

(defvar forge-cp-inspect--in-flight (make-hash-table :test 'equal)
  "Set of target identities currently fetching Inspector details.")

(defvar forge-cp-inspect-follow-mode-enabled nil
  "Non-nil when moving cursor in `*forge-control-plane*' updates an open Inspector.")

(defvar forge-cp-inspect--follow-timer nil
  "Debounced timer for follow-cursor Inspector updates.")

(defvar forge-cp-inspect--last-follow-ident nil
  "Last section identity rendered by follow-cursor mode.")

(defvar-local forge-cp-inspect--target-kind nil
  "Current target kind in `*forge-cp-inspect*': `'ticket' or `'cr'.")

(defvar-local forge-cp-inspect--target nil
  "Current `forge-cp-ticket' or `forge-cp-cr' displayed in `*forge-cp-inspect*'.")

(defvar-local forge-cp-inspect--parent-ticket nil
  "Enclosing `forge-cp-ticket' when inspecting a `forge-cp-cr'.")

;; Testable async overrides
(defvar forge-cp-inspect-fetch-pr-fn nil
  "Optional override `(fn repo number include-files-p callback)' for tests.")

(defvar forge-cp-inspect-fetch-issue-fn nil
  "Optional override `(fn repo number callback)' for tests.")

(defvar forge-cp-inspect-reply-fn nil
  "Optional override `(fn thread-id body callback)' for tests.")

(defvar forge-cp-inspect-resolve-fn nil
  "Optional override `(fn thread-id resolve-p callback)' for tests.")

(defvar forge-cp-inspect-comment-fn nil
  "Optional override `(fn kind repo number body callback)' for tests.")

(defvar forge-cp-inspect-review-fn nil
  "Optional override `(fn repo number event body callback)' for tests.")

(defvar forge-cp-inspect-edit-issue-fn nil
  "Optional override `(fn repo number changes callback)' for tests.")

(defvar forge-cp-inspect-set-issue-state-fn nil
  "Optional override `(fn repo number state callback &optional reason)' for tests.")

(defvar forge-cp-inspect-fetch-labels-fn nil
  "Optional override `(fn repo callback)' for tests.")

(defvar forge-cp-inspect--issue-edit-in-flight (make-hash-table :test 'equal)
  "Set of ticket IDs currently saving an issue edit to GitHub.")

;;;; Magit Section Classes

(defclass forge-cp-inspect-root-section (magit-section) ())
(defclass forge-cp-inspect-story-section (magit-section) ())
(defclass forge-cp-inspect-body-section (magit-section) ())
(defclass forge-cp-inspect-prs-section (magit-section) ())
(defclass forge-cp-inspect-threads-group-section (magit-section) ())
(defclass forge-cp-inspect-thread-section (magit-section) ())
(defclass forge-cp-inspect-comments-group-section (magit-section) ())
(defclass forge-cp-inspect-comment-section (magit-section) ())

(cl-defmethod magit-section-ident-value ((section forge-cp-inspect-story-section))
  "Return stable identity for a linked Story SECTION."
  (forge-cp-ticket-id (oref section value)))

(cl-defmethod magit-section-ident-value ((section forge-cp-inspect-thread-section))
  "Return stable identity for a review thread SECTION."
  (let ((th (oref section value)))
    (or (forge-cp-review-thread-id th)
        (format "%s:%s"
                (or (forge-cp-review-thread-path th) "")
                (or (forge-cp-review-thread-line th) 0)))))

(cl-defmethod magit-section-ident-value ((section forge-cp-inspect-comment-section))
  "Return stable identity for a comment SECTION."
  (let ((cm (oref section value)))
    (or (forge-cp-comment-id cm)
        (format "%s:%s"
                (or (forge-cp-comment-author cm) "")
                (or (forge-cp-comment-created-at cm) "")))))

;;;; Cache Helpers

(defun forge-cp-inspect-clear-cache ()
  "Clear cached Story and PR inspector payloads."
  (clrhash forge-cp-inspect--cache)
  (clrhash forge-cp-inspect--in-flight))

(defun forge-cp-inspect--ticket-cache-key (ticket)
  "Compute state-sensitive cache key for `forge-cp-ticket' TICKET."
  (format "issue|%s|%s|%d/%d"
          (or (forge-cp-ticket-id ticket) "")
          (or (forge-cp-ticket-board-status ticket) "")
          (or (forge-cp-ticket-checklist-done ticket) 0)
          (or (forge-cp-ticket-checklist-total ticket) 0)))

(defun forge-cp-inspect--cr-cache-key (cr)
  "Compute state-sensitive cache key for `forge-cp-cr' CR."
  (concat "pr|" (forge-cp-ui--cr-cache-key cr)))

(defun forge-cp-inspect--invalidate-current ()
  "Invalidate cached Inspector data for the currently displayed target."
  (when (buffer-live-p (get-buffer forge-cp-inspect-buffer-name))
    (with-current-buffer forge-cp-inspect-buffer-name
      (pcase forge-cp-inspect--target-kind
        ('ticket
         (when forge-cp-inspect--target
           (remhash (forge-cp-inspect--ticket-cache-key forge-cp-inspect--target)
                    forge-cp-inspect--cache)))
        ('cr
         (when forge-cp-inspect--target
           (remhash (forge-cp-inspect--cr-cache-key forge-cp-inspect--target)
                    forge-cp-inspect--cache)
           (remhash (forge-cp-ui--cr-cache-key forge-cp-inspect--target)
                    forge-cp-ui--detail-cache)))))))

;;;; Markdown & Diff Hunk Formatting

(defun forge-cp-inspect--format-inline-md (line)
  "Apply lightweight inline faces (`code', `@user') to a single Markdown LINE."
  (let ((out (copy-sequence line))
        (pos 0))
    (while (string-match "`\\([^`\n]+\\)`" out pos)
      (let ((m-start (match-beginning 0))
            (m-end (match-end 0)))
        (add-text-properties m-start m-end
                             '(font-lock-face font-lock-constant-face)
                             out)
        (setq pos m-end)))
    (setq pos 0)
    (while (string-match "\\(?:\\`\\|[[:space:](]\\)\\(@[A-Za-z0-9_.-]+\\)" out pos)
      (let ((u-start (match-beginning 1))
            (u-end (match-end 1)))
        (add-text-properties u-start u-end
                             '(font-lock-face forge-cp-branch)
                             out)
        (setq pos u-end)))
    out))

(defun forge-cp-inspect--insert-markdown (text &optional indent checklist-ticket)
  "Insert Markdown TEXT with clean indentation and faces.
When CHECKLIST-TICKET is a `forge-cp-ticket' with a GitHub repo and number,
attaches interactive checklist text properties to non-fenced task items."
  (let ((pad (or indent "  "))
        (body (string-trim-right (or text "")))
        (in-fence nil)
        (task-idx 0)
        (interactive-chk-p (and checklist-ticket
                                (forge-cp-ticket-repo checklist-ticket)
                                (integerp (forge-cp-ticket-number checklist-ticket))
                                (not (equal (forge-cp-ticket-id checklist-ticket) "UNLINKED")))))
    (if (string-empty-p body)
        (insert pad (propertize "(no description provided)\n"
                                'font-lock-face 'forge-cp-header-meta))
      (dolist (raw (split-string body "\n"))
        (let ((line (string-trim-right raw "\r")))
          (cond
           ((string-match-p "\\`[[:space:]]*\\(?:```\\|~~~\\)" line)
            (setq in-fence (not in-fence))
            (insert pad (propertize line 'font-lock-face 'forge-cp-header-meta) "\n"))
           (in-fence
            (insert pad "  " (propertize line 'font-lock-face 'font-lock-constant-face) "\n"))
           ((string-match "\\`\\(#+\\)[[:space:]]+\\(.+\\)\\'" line)
            (let ((level (length (match-string 1 line)))
                  (line-start (point)))
              (insert pad
                      (propertize (match-string 2 line) 'font-lock-face 'forge-cp-ticket-id)
                      "\n")
              (put-text-property line-start (1- (point))
                                 'forge-cp-md-heading-level level)))
           ((string-match
             "\\`\\([[:space:]]*\\)[-*+][[:space:]]+\\[\\([ xX]\\)\\]\\(?:[[:space:]]+\\(.*\\)\\|\\'\\)\\'"
             line)
            (let* ((sub-pad (match-string 1 line))
                   (checked (not (string= (match-string 2 line) " ")))
                   (raw-rest (or (match-string 3 line) ""))
                   (rest (forge-cp-inspect--format-inline-md raw-rest))
                   (box (if checked
                            (propertize "☑" 'font-lock-face 'forge-cp-ci-pass)
                          (propertize "☐" 'font-lock-face 'forge-cp-header-meta)))
                   (line-start (point)))
              (insert pad sub-pad box " "
                      (if checked
                          (propertize rest 'font-lock-face 'forge-cp-header-meta)
                        rest))
              (when interactive-chk-p
                (add-text-properties
                 line-start (point)
                 (list 'forge-cp-checklist-index task-idx
                       'forge-cp-checklist-ticket checklist-ticket
                       'mouse-face 'highlight
                       'help-echo "Toggle task checkbox (x or RET)")))
              (insert "\n")
              (setq task-idx (1+ task-idx))))
           ((string-match "\\`>[[:space:]]?\\(.*\\)\\'" line)
            (insert pad
                    (propertize (concat "│ " (match-string 1 line))
                                'font-lock-face 'forge-cp-header-meta)
                    "\n"))
           (t
            (insert pad (forge-cp-inspect--format-inline-md line) "\n"))))))))

(defun forge-cp-inspect--insert-diff-hunk (hunk &optional indent max-lines)
  "Insert syntax-colored unified diff HUNK (last MAX-LINES lines)."
  (when (and (stringp hunk) (not (string-empty-p (string-trim hunk))))
    (let* ((pad (or indent "      "))
           (limit (or max-lines 10))
           (lines (split-string (string-trim-right hunk) "\n"))
           (header-line (when (and lines (string-prefix-p "@@" (car lines)))
                          (car lines)))
           (body-lines (if header-line (cdr lines) lines))
           (tail (if (> (length body-lines) limit)
                     (last body-lines limit)
                   body-lines)))
      (when header-line
        (insert pad (propertize header-line 'font-lock-face 'forge-cp-header-meta) "\n"))
      (when (> (length body-lines) limit)
        (insert pad (propertize "…\n" 'font-lock-face 'forge-cp-header-meta)))
      (dolist (raw tail)
        (let* ((l (string-trim-right raw "\r"))
               (face (cond
                      ((string-prefix-p "+" l) 'forge-cp-ci-pass)
                      ((string-prefix-p "-" l) 'forge-cp-ci-fail)
                      (t 'forge-cp-header-meta))))
          (insert pad (propertize l 'font-lock-face face) "\n"))))))

(defun forge-cp-inspect--format-checklist-bar (done total &optional width)
  "Render `[███░░] ☑ DONE/TOTAL' progress bar."
  (let* ((w (max 3 (or width 6)))
         (filled (if (> total 0)
                     (round (* (float w) (/ (float done) (float total))))
                   0))
         (empty (max 0 (- w filled))))
    (concat (propertize "[" 'font-lock-face 'forge-cp-header-meta)
            (propertize (make-string filled ?█) 'font-lock-face 'forge-cp-ci-pass)
            (propertize (make-string empty ?░) 'font-lock-face 'forge-cp-header-meta)
            (propertize "]" 'font-lock-face 'forge-cp-header-meta)
            " "
            (propertize (format "☑ %d/%d tasks" done total)
                        'font-lock-face
                        (if (= done total) 'forge-cp-ci-pass 'forge-cp-ticket-status-active)))))

;;;; Rendering Story & PR Inspector Views

(defun forge-cp-inspect--insert-comment (cm &optional indent)
  "Insert a `forge-cp-inspect-comment-section' for `forge-cp-comment' CM."
  (let* ((pad (or indent "    "))
         (author (or (forge-cp-comment-author cm) "user"))
         (age (or (forge-cp-format-relative-age (forge-cp-comment-created-at cm)) "")))
    (magit-insert-section (forge-cp-inspect-comment-section cm nil)
      (magit-insert-heading
        (concat pad
                (propertize (concat "@" author) 'font-lock-face 'forge-cp-branch)
                (if (string-empty-p age)
                    ""
                  (concat " · " (propertize age 'font-lock-face 'forge-cp-header-meta)))))
      (forge-cp-inspect--insert-markdown (forge-cp-comment-body cm) (concat pad "  "))
      (insert "\n"))))

(defun forge-cp-inspect--insert-thread (th &optional start-folded)
  "Insert a `forge-cp-inspect-thread-section' for `forge-cp-review-thread' TH."
  (let* ((path (or (forge-cp-review-thread-path th) "file"))
         (line (forge-cp-review-thread-line th))
         (resolved-p (forge-cp-review-thread-is-resolved th))
         (outdated-p (forge-cp-review-thread-is-outdated th))
         (comments (forge-cp-review-thread-comments th))
         (loc (if line (format "%s:%d" path line) path))
         (icon (if resolved-p
                   (propertize "✓" 'font-lock-face 'forge-cp-ci-pass)
                 (propertize "💬" 'font-lock-face 'forge-cp-ci-running))))
    (magit-insert-section (forge-cp-inspect-thread-section th start-folded)
      (magit-insert-heading
        (concat "    " icon " "
                (propertize loc 'font-lock-face 'bold)
                (if outdated-p
                    (concat " " (propertize "[outdated]" 'font-lock-face 'forge-cp-header-meta))
                  "")
                (propertize (format " (%d)" (length comments))
                            'font-lock-face 'forge-cp-header-meta)))
      (forge-cp-inspect--insert-diff-hunk (forge-cp-review-thread-diff-hunk th) "      " 8)
      (dolist (cm comments)
        (forge-cp-inspect--insert-comment cm "      ")))))

(defun forge-cp-inspect--make-help-pill ()
  "Create interactive `[?] help' pill for `*forge-cp-inspect*'."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (mouse-set-point ev)
                  (call-interactively #'forge-cp-inspect-dispatch)))
    (propertize "[?] help"
                'font-lock-face 'forge-cp-header-meta
                'forge-cp-inspect-help-action t
                'mouse-face 'highlight
                'help-echo "Open Inspector command help menu (? or click)"
                'keymap map)))

(defun forge-cp-inspect--render-ticket (ticket details loading-p)
  "Render Story/Issue TICKET with optional DETAILS plist into current buffer."
  (let* ((status (or (forge-cp-ticket-board-status ticket) "Active"))
         (issue-state (or (plist-get details :state) (forge-cp-ticket-state ticket)))
         (closed-p (and (stringp issue-state) (string= (upcase issue-state) "CLOSED")))
         (id (or (forge-cp-ticket-id ticket) "UNLINKED"))
         (title (or (plist-get details :title) (forge-cp-ticket-title ticket) ""))
         (body (or (plist-get details :body) (forge-cp-ticket-body ticket) ""))
         (labels (if (plist-member details :labels)
                     (plist-get details :labels)
                   (forge-cp-ticket-labels ticket)))
         (assignees (plist-get details :assignees))
         (comments (plist-get details :comments))
         (chk (forge-cp-parse-markdown-checklist body))
         (chk-done (car chk))
         (chk-total (cdr chk))
         (crs (forge-cp-ticket-crs ticket))
         (follow-str (if forge-cp-inspect-follow-mode-enabled "Follow: ON" "Follow: OFF")))
    (insert " "
            (propertize (format "[%s]" status) 'font-lock-face 'forge-cp-ticket-status-active)
            (if closed-p
                (concat " " (propertize "[CLOSED]" 'font-lock-face 'forge-cp-status-closed))
              "")
            " "
            (propertize id 'font-lock-face 'forge-cp-header-title)
            "  "
            (propertize follow-str 'font-lock-face
                        (if forge-cp-inspect-follow-mode-enabled
                            'forge-cp-ci-pass
                          'forge-cp-header-meta))
            "  "
            (forge-cp-inspect--make-help-pill)
            "\n "
            (propertize title 'font-lock-face 'bold)
            "\n")
    (when (or labels assignees)
      (insert " "
              (if labels
                  (propertize (format "Labels: %s  " (string-join labels ", "))
                              'font-lock-face 'forge-cp-header-meta)
                "")
              (if assignees
                  (propertize (format "Assignees: %s"
                                      (mapconcat (lambda (a) (concat "@" a)) assignees ", "))
                              'font-lock-face 'forge-cp-header-meta)
                "")
              "\n"))
    (when (> chk-total 0)
      (insert " " (forge-cp-inspect--format-checklist-bar chk-done chk-total 8) "\n"))
    (insert "\n")
    (when-let* ((err (and details (not (plist-get details :ok)) (plist-get details :error))))
      (insert " " (propertize (format "ERROR: %s\n\n" err) 'font-lock-face 'forge-cp-error)))
    (magit-insert-section (forge-cp-inspect-body-section "description" nil)
      (magit-insert-heading (propertize " Description" 'font-lock-face 'forge-cp-ticket-id))
      (forge-cp-inspect--insert-markdown body "   " ticket)
      (insert "\n"))
    (when crs
      (magit-insert-section (forge-cp-inspect-prs-section "prs" nil)
        (magit-insert-heading
          (propertize (format " Linked PRs & Branches (%d)" (length crs))
                      'font-lock-face 'forge-cp-ticket-id))
        (dolist (cr crs)
          (let* ((repo (forge-cp-cr-repo cr))
                 (repo-s (file-name-nondirectory (or repo "")))
                 (repo-face (forge-cp-ui-repo-face repo))
                 (num (forge-cp-cr-number cr)))
            (insert "   "
                    (forge-cp-ui--format-action-pill cr)
                    "  "
                    (propertize repo-s 'font-lock-face repo-face)
                    (propertize (if num (format "#%d" num) ":local")
                                'font-lock-face 'bold)
                    "  "
                    (or (forge-cp-cr-title cr) "")
                    "\n")))
        (insert "\n")))
    (cond
     (loading-p
      (insert (propertize " Loading comments from GitHub…\n"
                          'font-lock-face 'forge-cp-ci-running)))
     (details
      (magit-insert-section (forge-cp-inspect-comments-group-section "comments" nil)
        (magit-insert-heading
          (propertize (format " Comments (%d)" (length comments))
                      'font-lock-face 'forge-cp-ticket-id))
        (if comments
            (dolist (cm comments)
              (forge-cp-inspect--insert-comment cm "   "))
          (insert (propertize "   (no comments yet — press `c' to add one)\n"
                              'font-lock-face 'forge-cp-header-meta))))))))

(defun forge-cp-inspect--render-cr (cr parent-ticket details loading-p)
  "Render PR/branch CR with optional PARENT-TICKET and DETAILS plist."
  (let* ((repo (or (forge-cp-cr-repo cr) ""))
         (num (forge-cp-cr-number cr))
         (ref (if num (format "%s#%d" repo num) (format "%s (local branch)" repo)))
         (title (or (plist-get details :title) (forge-cp-cr-title cr) ""))
         (body (or (plist-get details :body) (forge-cp-cr-body cr) ""))
         (head-br (or (plist-get details :head-branch) (forge-cp-cr-branch cr) ""))
         (base-br (or (plist-get details :base-branch) (forge-cp-cr-base-branch cr)))
         (labels (plist-get details :labels))
         (reviewers (plist-get details :reviewers))
         (threads (plist-get details :threads))
         (unresolved-threads (cl-remove-if #'forge-cp-review-thread-is-resolved threads))
         (resolved-threads (cl-remove-if-not #'forge-cp-review-thread-is-resolved threads))
         (comments (plist-get details :comments))
         (diff-str (forge-cp-ui--format-diffstat cr))
         (age-str (forge-cp-ui--format-freshness cr))
         (follow-str (if forge-cp-inspect-follow-mode-enabled "Follow: ON" "Follow: OFF")))
    (insert " "
            (forge-cp-ui--format-cr-status (forge-cp-cr-status cr))
            "  "
            (forge-cp-ui--format-ci (forge-cp-cr-ci-status cr))
            "  "
            (propertize ref 'font-lock-face 'forge-cp-header-title)
            (if (string-empty-p age-str) "" (concat "  " age-str))
            "  "
            (propertize follow-str 'font-lock-face
                        (if forge-cp-inspect-follow-mode-enabled
                            'forge-cp-ci-pass
                          'forge-cp-header-meta))
            "  "
            (forge-cp-inspect--make-help-pill)
            "\n "
            (propertize title 'font-lock-face 'bold)
            "\n "
            (propertize head-br 'font-lock-face 'forge-cp-branch)
            (if base-br
                (concat (propertize " → " 'font-lock-face 'forge-cp-header-meta)
                        (propertize base-br 'font-lock-face 'forge-cp-branch))
              "")
            (if (string-empty-p diff-str) "" (concat "   " diff-str))
            "\n")
    (when (or labels reviewers)
      (insert " "
              (if reviewers
                  (propertize (format "Reviewers: %s  " (string-join reviewers ", "))
                              'font-lock-face 'forge-cp-header-meta)
                "")
              (if labels
                  (propertize (format "Labels: %s" (string-join labels ", "))
                              'font-lock-face 'forge-cp-header-meta)
                "")
              "\n"))
    (insert "\n")
    (when-let* ((err (and details (not (plist-get details :ok)) (plist-get details :error))))
      (insert " " (propertize (format "ERROR: %s\n\n" err) 'font-lock-face 'forge-cp-error)))
    ;; Linked Story summary & checklist
    (when (and parent-ticket
               (not (equal (forge-cp-ticket-id parent-ticket) "UNLINKED")))
      (let* ((s-body (or (forge-cp-ticket-body parent-ticket) ""))
             (s-chk (forge-cp-parse-markdown-checklist s-body)))
        (magit-insert-section (forge-cp-inspect-story-section parent-ticket t)
          (magit-insert-heading
            (concat " "
                    (propertize "Linked Story: " 'font-lock-face 'forge-cp-ticket-id)
                    (propertize (or (forge-cp-ticket-short-id parent-ticket) "")
                                'font-lock-face (forge-cp-ui-repo-face
                                                 (forge-cp-ticket-repo parent-ticket)))
                    "  "
                    (or (forge-cp-ticket-title parent-ticket) "")
                    (if (> (cdr s-chk) 0)
                        (concat "  "
                                (propertize (format "☑ %d/%d" (car s-chk) (cdr s-chk))
                                            'font-lock-face 'forge-cp-header-meta))
                      "")))
          (forge-cp-inspect--insert-markdown s-body "   " parent-ticket)
          (insert "\n"))))
    ;; PR / Branch Description
    (magit-insert-section (forge-cp-inspect-body-section "pr-body" nil)
      (magit-insert-heading (propertize " Description" 'font-lock-face 'forge-cp-ticket-id))
      (if (eq (forge-cp-cr-status cr) 'not-opened)
          (insert "   "
                  (propertize "Local branch (no Pull Request opened on GitHub yet).\n\n"
                              'font-lock-face 'forge-cp-header-meta))
        (forge-cp-inspect--insert-markdown body "   ")
        (insert "\n")))
    ;; Review Threads & Comments for GitHub PRs
    (when num
      (cond
       (loading-p
        (insert (propertize " Loading review threads & comments from GitHub…\n"
                            'font-lock-face 'forge-cp-ci-running)))
       (details
        (magit-insert-section (forge-cp-inspect-threads-group-section "unresolved" nil)
          (magit-insert-heading
            (propertize (format " Unresolved Review Threads (%d)" (length unresolved-threads))
                        'font-lock-face
                        (if unresolved-threads 'forge-cp-ci-running 'forge-cp-ticket-id)))
          (if unresolved-threads
              (dolist (th unresolved-threads)
                (forge-cp-inspect--insert-thread th nil))
            (insert (propertize "    (no unresolved review threads)\n\n"
                                'font-lock-face 'forge-cp-header-meta))))
        (when resolved-threads
          (magit-insert-section (forge-cp-inspect-threads-group-section "resolved" t)
            (magit-insert-heading
              (propertize (format " Resolved Review Threads (%d)" (length resolved-threads))
                          'font-lock-face 'forge-cp-header-meta))
            (dolist (th resolved-threads)
              (forge-cp-inspect--insert-thread th nil))))
        (magit-insert-section (forge-cp-inspect-comments-group-section "pr-comments" nil)
          (magit-insert-heading
            (propertize (format " PR Comments (%d)" (length comments))
                        'font-lock-face 'forge-cp-ticket-id))
          (if comments
              (dolist (cm comments)
                (forge-cp-inspect--insert-comment cm "   "))
            (insert (propertize "   (no general PR comments — press `c' to add one)\n"
                                'font-lock-face 'forge-cp-header-meta)))))))))

(defun forge-cp-inspect--render-buffer (buf)
  "Re-render `*forge-cp-inspect*' BUF from its current target and cache."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((inhibit-read-only t)
             (saved-line (line-number-at-pos))
             (kind forge-cp-inspect--target-kind)
             (target forge-cp-inspect--target)
             (parent forge-cp-inspect--parent-ticket))
        (forge-cp-ui--snapshot-visibility)
        (setq-local magit-section-cache-visibility t)
        (erase-buffer)
        (magit-insert-section (forge-cp-inspect-root-section)
          (pcase kind
            ('cr
             (let* ((key (forge-cp-inspect--cr-cache-key target))
                    (details (gethash key forge-cp-inspect--cache))
                    (loading (gethash key forge-cp-inspect--in-flight)))
               (forge-cp-inspect--render-cr target parent details loading)))
            ('ticket
             (let* ((key (forge-cp-inspect--ticket-cache-key target))
                    (details (gethash key forge-cp-inspect--cache))
                    (loading (gethash key forge-cp-inspect--in-flight)))
               (forge-cp-inspect--render-ticket target details loading)))
            (_
             (insert (propertize " Select a Story or PR / branch to inspect.\n"
                                 'font-lock-face 'forge-cp-header-meta)))))
        (when magit-root-section
          (let ((magit-section-cache-visibility nil))
            (magit-section-show magit-root-section)))
        (goto-char (point-min))
        (forward-line (max 0 (1- saved-line)))
        (magit-section-update-highlight)))))

(defun forge-cp-inspect--ensure-loaded (buf &optional force)
  "Fetch Tier-2 GitHub Inspector details for BUF's target if needed."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (pcase forge-cp-inspect--target-kind
        ('cr
         (let* ((cr forge-cp-inspect--target)
                (repo (forge-cp-cr-repo cr))
                (num (forge-cp-cr-number cr))
                (key (forge-cp-inspect--cr-cache-key cr)))
           (when force (remhash key forge-cp-inspect--cache))
           (when (and repo (integerp num)
                      (null (gethash key forge-cp-inspect--cache))
                      (not (gethash key forge-cp-inspect--in-flight)))
             (puthash key t forge-cp-inspect--in-flight)
             (forge-cp-inspect--render-buffer buf)
             (let ((fetcher (or forge-cp-inspect-fetch-pr-fn
                                #'forge-cp-github-fetch-pr-details-async)))
               (funcall
                fetcher repo num nil
                (lambda (res)
                  (remhash key forge-cp-inspect--in-flight)
                  (puthash key res forge-cp-inspect--cache)
                  (forge-cp-inspect--render-buffer buf)))))))
        ('ticket
         (let* ((tkt forge-cp-inspect--target)
                (repo (forge-cp-ticket-repo tkt))
                (num (forge-cp-ticket-number tkt))
                (key (forge-cp-inspect--ticket-cache-key tkt)))
           (when force (remhash key forge-cp-inspect--cache))
           (when (and repo (integerp num)
                      (null (gethash key forge-cp-inspect--cache))
                      (not (gethash key forge-cp-inspect--in-flight)))
             (puthash key t forge-cp-inspect--in-flight)
             (forge-cp-inspect--render-buffer buf)
             (let ((fetcher (or forge-cp-inspect-fetch-issue-fn
                                #'forge-cp-github-fetch-issue-details-async)))
               (funcall
                fetcher repo num
                (lambda (res)
                  (remhash key forge-cp-inspect--in-flight)
                  (puthash key res forge-cp-inspect--cache)
                  (forge-cp-inspect--render-buffer buf)))))))))))

;;;; Opening & Follow-Cursor Mode

(defun forge-cp-inspect--show-target (kind target parent-ticket select-pane-p)
  "Display KIND (`'cr' or `'ticket') TARGET in `*forge-cp-inspect*'."
  (let ((buf (get-buffer-create forge-cp-inspect-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'forge-cp-inspect-mode)
        (forge-cp-inspect-mode))
      (setq forge-cp-inspect--target-kind kind
            forge-cp-inspect--target target
            forge-cp-inspect--parent-ticket parent-ticket))
    (forge-cp-inspect--render-buffer buf)
    (if select-pane-p
        (let ((win (forge-cp--display-in-right-pane buf)))
          (set-window-parameter win 'magit-dedicated t))
      (when-let* ((right-win (forge-cp-ui--find-right-pane)))
        (when (eq (window-buffer right-win) buf)
          (set-window-point right-win (point-min)))))
    (forge-cp-inspect--ensure-loaded buf nil)
    buf))

;;;###autoload
(defun forge-cp-inspect-at-point ()
  "Open `*forge-cp-inspect*' in the right split for the Story or CR at point."
  (interactive)
  (let ((cr (forge-cp-ui--cr-at-point))
        (tkt (forge-cp-ui--ticket-at-point)))
    (cond
     (cr
      (forge-cp-ui--ack-antigravity-for-cr cr)
      (forge-cp-inspect--show-target 'cr cr tkt t))
     (tkt
      (forge-cp-inspect--show-target 'ticket tkt nil t))
     (t
      (user-error "Move point to a Story or PR / branch row first")))))

(defun forge-cp-inspect--maybe-follow-cursor ()
  "Update `*forge-cp-inspect*' on cursor move ONLY if already open in right pane."
  (when (and forge-cp-inspect-follow-mode-enabled
             (eq (current-buffer) (get-buffer forge-cp-buffer-name)))
    (when-let* ((right-win (forge-cp-ui--find-right-pane))
                (insp-buf (get-buffer forge-cp-inspect-buffer-name)))
      ;; Guard: never clobber a ghostel terminal, coding agent, Magit, or CI log buffer!
      (when (eq (window-buffer right-win) insp-buf)
        (let* ((cr (forge-cp-ui--cr-at-point))
               (tkt (forge-cp-ui--ticket-at-point))
               (ident (cond
                       (cr (concat "cr:" (forge-cp-ui-cr-ident cr)))
                       (tkt (concat "tkt:" (or (forge-cp-ticket-id tkt) "")))
                       (t nil))))
          (when (and ident (not (equal ident forge-cp-inspect--last-follow-ident)))
            (setq forge-cp-inspect--last-follow-ident ident)
            (when (timerp forge-cp-inspect--follow-timer)
              (cancel-timer forge-cp-inspect--follow-timer))
            (setq forge-cp-inspect--follow-timer
                  (run-at-time
                   0.12 nil
                   (lambda ()
                     (setq forge-cp-inspect--follow-timer nil)
                     (when-let* ((cp-buf (get-buffer forge-cp-buffer-name))
                                 (rw (forge-cp-ui--find-right-pane))
                                 (ib (get-buffer forge-cp-inspect-buffer-name)))
                       (when (and (buffer-live-p cp-buf)
                                  (eq (window-buffer rw) ib))
                         (with-current-buffer cp-buf
                           (let ((cur-cr (forge-cp-ui--cr-at-point))
                                 (cur-tkt (forge-cp-ui--ticket-at-point)))
                             (cond
                              (cur-cr
                               (forge-cp-inspect--show-target 'cr cur-cr cur-tkt nil))
                              (cur-tkt
                               (forge-cp-inspect--show-target 'ticket cur-tkt nil nil))))))))))))))))

;;;###autoload
(defun forge-cp-inspect-toggle-follow ()
  "Toggle follow-cursor preview mode for `*forge-cp-inspect*'."
  (interactive)
  (setq forge-cp-inspect-follow-mode-enabled
        (not forge-cp-inspect-follow-mode-enabled))
  (setq forge-cp-inspect--last-follow-ident nil)
  (when-let* ((cp-buf (get-buffer forge-cp-buffer-name)))
    (with-current-buffer cp-buf
      (if forge-cp-inspect-follow-mode-enabled
          (add-hook 'post-command-hook #'forge-cp-inspect--maybe-follow-cursor nil t)
        (remove-hook 'post-command-hook #'forge-cp-inspect--maybe-follow-cursor t))))
  (when-let* ((insp-buf (get-buffer forge-cp-inspect-buffer-name)))
    (forge-cp-inspect--render-buffer insp-buf))
  (message "forge-cp: Inspector follow-cursor mode %s"
           (if forge-cp-inspect-follow-mode-enabled "enabled" "disabled")))

;;;; Inspector Interactive Commands

(defun forge-cp-inspect--thread-at-point ()
  "Return `forge-cp-review-thread' enclosing point in `*forge-cp-inspect*', or nil."
  (let ((sec (magit-current-section)))
    (while (and sec (not (object-of-class-p sec 'forge-cp-inspect-thread-section)))
      (setq sec (oref sec parent)))
    (and sec (oref sec value))))

(defun forge-cp-inspect--comment-at-point ()
  "Return `forge-cp-comment' enclosing point in `*forge-cp-inspect*', or nil."
  (let ((sec (magit-current-section)))
    (while (and sec (not (object-of-class-p sec 'forge-cp-inspect-comment-section)))
      (setq sec (oref sec parent)))
    (and sec (oref sec value))))

(defun forge-cp-inspect--checklist-at-point ()
  "Return `(TICKET . TASK-INDEX)' if point is on an interactive task line, or nil."
  (let* ((pos (point))
         (bol (line-beginning-position))
         (idx (or (get-text-property pos 'forge-cp-checklist-index)
                  (get-text-property bol 'forge-cp-checklist-index)))
         (tkt (or (get-text-property pos 'forge-cp-checklist-ticket)
                  (get-text-property bol 'forge-cp-checklist-ticket))))
    (when (and (integerp idx) tkt)
      (cons tkt idx))))

(defun forge-cp-inspect-visit-thread-location ()
  "Toggle task checkbox, jump to `file:line' for review thread, or toggle section."
  (interactive)
  (let ((help-action (get-text-property (point) 'forge-cp-inspect-help-action))
        (chk (forge-cp-inspect--checklist-at-point))
        (th (forge-cp-inspect--thread-at-point)))
    (cond
     (help-action
      (call-interactively #'forge-cp-inspect-dispatch))
     (chk
      (forge-cp-inspect-toggle-checkbox))
     ((and th (eq forge-cp-inspect--target-kind 'cr))
      (let* ((cr forge-cp-inspect--target)
             (wt (and cr (forge-cp-cr-worktree cr)))
             (wt-path (and wt (forge-cp-worktree-path wt)))
             (rel-path (forge-cp-review-thread-path th))
             (line (forge-cp-review-thread-line th)))
        (cond
         ((and wt-path (file-directory-p wt-path)
               (stringp rel-path) (not (string-empty-p rel-path)))
          (let ((abs-file (expand-file-name rel-path wt-path)))
            (unless (file-exists-p abs-file)
              (user-error "File does not exist in local worktree: %s" abs-file))
            (let* ((buf (find-file-noselect abs-file))
                   (win (forge-cp--display-in-right-pane buf)))
              (set-window-parameter win 'magit-dedicated nil)
              (with-selected-window win
                (when (and (integerp line) (> line 0))
                  (goto-char (point-min))
                  (forward-line (1- line))
                  (recenter))))))
         (t
          (let* ((first-cm (car (forge-cp-review-thread-comments th)))
                 (url (or (and first-cm (forge-cp-comment-url first-cm))
                          (forge-cp-cr-url cr))))
            (if url
                (browse-url url)
              (user-error "No local worktree checked out for %s"
                          (or (forge-cp-cr-branch cr) "PR"))))))))
     ((magit-current-section)
      (magit-section-toggle (magit-current-section))))))

(defun forge-cp-inspect--next-md-heading (start limit &optional max-level)
  "Return position of next visible Markdown heading in [START, LIMIT).
When MAX-LEVEL is non-nil, require heading level <= MAX-LEVEL."
  (save-excursion
    (goto-char start)
    (let ((found nil))
      (while (and (not found) (< (point) limit))
        (let ((lvl (get-text-property (point) 'forge-cp-md-heading-level)))
          (if (and lvl
                   (or (null max-level) (<= lvl max-level))
                   (not (get-char-property (point) 'invisible)))
              (progn
                (skip-chars-forward " \t")
                (setq found (point)))
            (goto-char (or (next-single-property-change
                            (point) 'forge-cp-md-heading-level nil limit)
                           limit)))))
      found)))

(defun forge-cp-inspect--prev-md-heading (start limit &optional max-level)
  "Return position of previous visible Markdown heading in [LIMIT, START).
Searches backward from START down to LIMIT.
When MAX-LEVEL is non-nil, require heading level <= MAX-LEVEL."
  (save-excursion
    (goto-char start)
    (let ((found nil))
      (while (and (not found) (> (point) limit))
        (let* ((prev (or (previous-single-property-change
                          (point) 'forge-cp-md-heading-level nil limit)
                         limit))
               (lvl (get-text-property prev 'forge-cp-md-heading-level)))
          (goto-char prev)
          (when (and lvl
                     (or (null max-level) (<= lvl max-level))
                     (not (get-char-property (point) 'invisible)))
            (beginning-of-line)
            (skip-chars-forward " \t")
            (setq found (point)))))
      found)))

(defun forge-cp-inspect--step-next-section ()
  "Move forward one heading or sibling section in `*forge-cp-inspect*'."
  (when-let* ((cur (magit-current-section)))
    (let* ((on-heading-p (or (not (oref cur parent))
                             (= (line-beginning-position) (oref cur start))))
           (sec-end (oref cur end))
           (cur-lvl (and (not on-heading-p)
                         (or (get-text-property (line-beginning-position)
                                                'forge-cp-md-heading-level)
                             (when-let* ((prev-pos
                                          (forge-cp-inspect--prev-md-heading
                                           (line-beginning-position) (oref cur start))))
                               (get-text-property prev-pos 'forge-cp-md-heading-level)))))
           (md-next (and (not on-heading-p)
                         (null (oref cur children))
                         (< (line-end-position) sec-end)
                         (forge-cp-inspect--next-md-heading
                          (1+ (line-end-position)) sec-end cur-lvl))))
      (cond
       (md-next
        (goto-char md-next)
        t)
       ((when-let* ((next-sec (forge-cp-ui--next-sibling-target)))
          (magit-section-goto next-sec)
          t))))))

(defun forge-cp-inspect--step-prev-section ()
  "Move backward one heading or sibling section in `*forge-cp-inspect*'."
  (when-let* ((cur (magit-current-section)))
    (let* ((on-heading-p (or (not (oref cur parent))
                             (= (line-beginning-position) (oref cur start))))
           (cur-lvl (and (not on-heading-p)
                         (get-text-property (line-beginning-position)
                                            'forge-cp-md-heading-level)))
           (md-prev (and (not on-heading-p)
                         (null (oref cur children))
                         (forge-cp-inspect--prev-md-heading
                          (line-beginning-position) (oref cur start) cur-lvl))))
      (cond
       (md-prev
        (goto-char md-prev)
        t)
       ((and (not on-heading-p) (oref cur parent))
        (magit-section-goto cur)
        t)
       ((when-let* ((prev-sec (forge-cp-ui--prev-sibling-target)))
          (magit-section-goto prev-sec)
          t))))))

(defun forge-cp-inspect-next-section (&optional count)
  "Skip forward COUNT sections or Markdown headings at the same level (`]]')."
  (interactive "p")
  (let ((n (or count 1)))
    (if (< n 0)
        (forge-cp-inspect-prev-section (- n))
      (let ((origin (point))
            (moved nil))
        (dotimes (_ n)
          (when (forge-cp-inspect--step-next-section)
            (setq moved t)))
        (unless moved
          (goto-char origin)
          (message "forge-cp: no next section"))))))

(defun forge-cp-inspect-prev-section (&optional count)
  "Skip backward COUNT sections or Markdown headings at the same level (`[[')."
  (interactive "p")
  (let ((n (or count 1)))
    (if (< n 0)
        (forge-cp-inspect-next-section (- n))
      (let ((origin (point))
            (moved nil))
        (dotimes (_ n)
          (when (forge-cp-inspect--step-prev-section)
            (setq moved t)))
        (unless moved
          (goto-char origin)
          (message "forge-cp: no previous section"))))))

(defun forge-cp-inspect-reload ()
  "Force-reload Inspector details from GitHub."
  (interactive)
  (forge-cp-inspect--ensure-loaded (current-buffer) t))

(defun forge-cp-inspect-browse ()
  "Open the thread comment, PR, or Story at point in the browser."
  (interactive)
  (let* ((cm (forge-cp-inspect--comment-at-point))
         (th (forge-cp-inspect--thread-at-point))
         (th-cm (and th (car (forge-cp-review-thread-comments th))))
         (url (or (and cm (forge-cp-comment-url cm))
                  (and th-cm (forge-cp-comment-url th-cm))
                  (pcase forge-cp-inspect--target-kind
                    ('cr (and forge-cp-inspect--target
                              (forge-cp-cr-url forge-cp-inspect--target)))
                    ('ticket (and forge-cp-inspect--target
                                  (forge-cp-ticket-url forge-cp-inspect--target)))))))
    (if (and (stringp url) (not (string-empty-p url)))
        (browse-url url)
      (user-error "No URL available for item at point"))))

;;;; Mutation Follow-Up & Compose Callers

(defun forge-cp-inspect--after-mutation (ok err success-msg)
  "Handle mutation completion: report status, invalidate caches, and refresh."
  (if (not ok)
      (message "forge-cp: GitHub action failed: %s" (or err "unknown error"))
    (message "forge-cp: %s" success-msg)
    (forge-cp-inspect--invalidate-current)
    (when-let* ((insp-buf (get-buffer forge-cp-inspect-buffer-name)))
      (forge-cp-inspect--ensure-loaded insp-buf t))
    (when (functionp forge-cp-ui-refresh-fn)
      (funcall forge-cp-ui-refresh-fn t))))

(defun forge-cp-inspect-reply ()
  "Reply to the review thread at point (or add a top-level comment)."
  (interactive)
  (if-let* ((th (forge-cp-inspect--thread-at-point))
            (tid (forge-cp-review-thread-id th)))
      (let* ((loc (if (forge-cp-review-thread-line th)
                      (format "%s:%d"
                              (forge-cp-review-thread-path th)
                              (forge-cp-review-thread-line th))
                    (forge-cp-review-thread-path th)))
             (reply-fn (or forge-cp-inspect-reply-fn
                           #'forge-cp-github-reply-review-thread-async)))
        (forge-cp-compose-open
         (format "Reply to thread (%s)" loc)
         nil
         (lambda (body)
           (message "Posting reply to %s..." loc)
           (funcall reply-fn tid body
                    (lambda (ok err)
                      (forge-cp-inspect--after-mutation
                       ok err (format "Replied to %s" loc)))))))
    (forge-cp-inspect-comment)))

(defun forge-cp-inspect-comment ()
  "Open Magit-style compose buffer to post a top-level Issue or PR comment."
  (interactive)
  (pcase forge-cp-inspect--target-kind
    ('cr
     (let* ((cr forge-cp-inspect--target)
            (repo (and cr (forge-cp-cr-repo cr)))
            (num (and cr (forge-cp-cr-number cr)))
            (comment-fn (or forge-cp-inspect-comment-fn
                            #'forge-cp-github-add-comment-async)))
       (unless (and repo (integerp num))
         (user-error "Cannot comment on a local branch without an open GitHub PR"))
       (forge-cp-compose-open
        (format "Comment on PR %s#%d" repo num)
        nil
        (lambda (body)
          (message "Posting comment to %s#%d..." repo num)
          (funcall comment-fn 'pr repo num body
                   (lambda (ok err)
                     (forge-cp-inspect--after-mutation
                      ok err (format "Posted comment on %s#%d" repo num))))))))
    ('ticket
     (let* ((tkt forge-cp-inspect--target)
            (repo (and tkt (forge-cp-ticket-repo tkt)))
            (num (and tkt (forge-cp-ticket-number tkt)))
            (comment-fn (or forge-cp-inspect-comment-fn
                            #'forge-cp-github-add-comment-async)))
       (unless (and repo (integerp num))
         (user-error "No GitHub Issue associated with this Story"))
       (forge-cp-compose-open
        (format "Comment on Issue %s#%d" repo num)
        nil
        (lambda (body)
          (message "Posting comment to %s#%d..." repo num)
          (funcall comment-fn 'issue repo num body
                   (lambda (ok err)
                     (forge-cp-inspect--after-mutation
                      ok err (format "Posted comment on %s#%d" repo num))))))))
    (_
     (user-error "Nothing inspected to comment on"))))

(defun forge-cp-inspect-toggle-resolve ()
  "Toggle Markdown task checkbox at point, or resolve/unresolve review thread."
  (interactive)
  (if (forge-cp-inspect--checklist-at-point)
      (forge-cp-inspect-toggle-checkbox)
    (let* ((th (forge-cp-inspect--thread-at-point))
           (tid (and th (forge-cp-review-thread-id th))))
      (unless tid
        (user-error "Move point to a review thread or task checkbox first"))
      (let* ((currently-resolved (forge-cp-review-thread-is-resolved th))
             (target-resolve (not currently-resolved))
             (verb (if target-resolve "Resolve" "Unresolve"))
             (loc (if (forge-cp-review-thread-line th)
                      (format "%s:%d"
                              (forge-cp-review-thread-path th)
                              (forge-cp-review-thread-line th))
                    (forge-cp-review-thread-path th)))
             (resolve-fn (or forge-cp-inspect-resolve-fn
                             #'forge-cp-github-set-thread-resolved-async)))
        (when (y-or-n-p (format "%s review thread on %s? " verb loc))
          (message "%sing thread on %s..." (substring verb 0 -1) loc)
          (funcall resolve-fn tid target-resolve
                   (lambda (ok err)
                     (forge-cp-inspect--after-mutation
                      ok err (format "%sd thread on %s" verb loc)))))))))

(defun forge-cp-inspect-review ()
  "Submit a Pull Request review (`Approve', `Request changes', or `Comment')."
  (interactive)
  (unless (eq forge-cp-inspect--target-kind 'cr)
    (user-error "PR reviews can only be submitted when inspecting a Pull Request"))
  (let* ((cr forge-cp-inspect--target)
         (repo (and cr (forge-cp-cr-repo cr)))
         (num (and cr (forge-cp-cr-number cr)))
         (review-fn (or forge-cp-inspect-review-fn
                        #'forge-cp-github-submit-pr-review-async)))
    (unless (and repo (integerp num))
      (user-error "No GitHub Pull Request open for this branch"))
    (let* ((choices '(("approve (quick — no comment)" . quick-approve)
                      ("approve (with comment)" . approve)
                      ("request-changes" . request-changes)
                      ("comment" . comment)))
           (picked (completing-read
                    (format "Submit review for %s#%d: " repo num)
                    (mapcar #'car choices) nil t))
           (action (cdr (assoc picked choices))))
      (pcase action
        ('quick-approve
         (when (y-or-n-p (format "Approve %s#%d without comment? " repo num))
           (message "Approving %s#%d..." repo num)
           (funcall review-fn repo num 'approve ""
                    (lambda (ok err)
                      (forge-cp-inspect--after-mutation
                       ok err (format "Approved %s#%d" repo num))))))
        ((or 'approve 'request-changes 'comment)
         (let ((allow-empty (eq action 'approve)))
           (forge-cp-compose-open
            (format "Review %s#%d [%s]" repo num action)
            allow-empty
            (lambda (body)
              (message "Submitting %s review on %s#%d..." action repo num)
              (funcall review-fn repo num action body
                       (lambda (ok err)
                         (forge-cp-inspect--after-mutation
                          ok err (format "Submitted %s review on %s#%d"
                                         action repo num))))))))))))

;;;; In-Place Issue Triage & Interactive Checklists

(defun forge-cp-inspect--current-ticket ()
  "Return the GitHub Issue `forge-cp-ticket' for the current Inspector view."
  (let ((tkt (pcase forge-cp-inspect--target-kind
               ('ticket forge-cp-inspect--target)
               ('cr forge-cp-inspect--parent-ticket)
               (_ nil))))
    (when (and tkt
               (forge-cp-ticket-repo tkt)
               (integerp (forge-cp-ticket-number tkt))
               (not (equal (forge-cp-ticket-id tkt) "UNLINKED")))
      tkt)))

(defun forge-cp-inspect-compute-label-diff (current-labels desired-labels)
  "Compute `(:add-labels LIST :remove-labels LIST)' between label lists.
Compares CURRENT-LABELS against DESIRED-LABELS after trimming and deduping."
  (cl-flet ((normalize (lst)
              (let ((seen (make-hash-table :test 'equal))
                    (out nil))
                (dolist (item lst)
                  (when (stringp item)
                    (let ((trimmed (string-trim item)))
                      (when (and (not (string-empty-p trimmed))
                                 (not (gethash trimmed seen)))
                        (puthash trimmed t seen)
                        (push trimmed out)))))
                (nreverse out))))
    (let* ((cur (normalize current-labels))
           (des (normalize desired-labels))
           (add (cl-remove-if (lambda (l) (member l cur)) des))
           (rem (cl-remove-if (lambda (l) (member l des)) cur)))
      (list :add-labels add :remove-labels rem))))

(defun forge-cp-inspect--apply-local-ticket-body (buf old-tkt new-body)
  "Update cached details and target struct in BUF for OLD-TKT with NEW-BODY."
  (let* ((old-key (forge-cp-inspect--ticket-cache-key old-tkt))
         (cached (gethash old-key forge-cp-inspect--cache))
         (chk (forge-cp-parse-markdown-checklist new-body))
         (updated (copy-forge-cp-ticket old-tkt)))
    (setf (forge-cp-ticket-body updated) new-body
          (forge-cp-ticket-checklist-done updated) (car chk)
          (forge-cp-ticket-checklist-total updated) (cdr chk))
    (let ((new-key (forge-cp-inspect--ticket-cache-key updated)))
      (when cached
        (remhash old-key forge-cp-inspect--cache)
        (puthash new-key
                 (plist-put (copy-sequence cached) :body new-body)
                 forge-cp-inspect--cache)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (eq forge-cp-inspect--target-kind 'ticket)
                   forge-cp-inspect--target
                   (equal (forge-cp-ticket-id forge-cp-inspect--target)
                          (forge-cp-ticket-id updated)))
          (setq forge-cp-inspect--target updated))
        (when (and (eq forge-cp-inspect--target-kind 'cr)
                   forge-cp-inspect--parent-ticket
                   (equal (forge-cp-ticket-id forge-cp-inspect--parent-ticket)
                          (forge-cp-ticket-id updated)))
          (setq forge-cp-inspect--parent-ticket updated)))
      (forge-cp-inspect--render-buffer buf))
    updated))

(defun forge-cp-inspect-toggle-checkbox ()
  "Toggle the Markdown task checkbox at point and persist via `gh issue edit'."
  (interactive)
  (let ((pair (forge-cp-inspect--checklist-at-point)))
    (unless pair
      (user-error "Move point to a Markdown task checkbox line first"))
    (let* ((tkt (car pair))
           (idx (cdr pair))
           (tid (forge-cp-ticket-id tkt))
           (repo (forge-cp-ticket-repo tkt))
           (num (forge-cp-ticket-number tkt))
           (insp-buf (current-buffer)))
      (unless (and repo (integerp num))
        (user-error "Cannot edit checklist: issue repository/number unavailable"))
      (when (gethash tid forge-cp-inspect--issue-edit-in-flight)
        (user-error "An issue update for %s is already in progress"
                    (or (forge-cp-ticket-short-id tkt) tid)))
      (let* ((cached (gethash (forge-cp-inspect--ticket-cache-key tkt)
                              forge-cp-inspect--cache))
             (cur-body (or (and cached (plist-get cached :body))
                           (forge-cp-ticket-body tkt)
                           ""))
             (toggled (forge-cp-toggle-markdown-checklist-item cur-body idx)))
        (unless toggled
          (user-error "Could not locate task item #%d in issue body" (1+ idx)))
        (let* ((new-body (car toggled))
               (checked-p (cdr toggled))
               (edit-fn (or forge-cp-inspect-edit-issue-fn
                            #'forge-cp-github-edit-issue-async))
               (short-id (or (forge-cp-ticket-short-id tkt) tid))
               (updated-tkt (forge-cp-inspect--apply-local-ticket-body insp-buf tkt new-body)))
          (puthash tid t forge-cp-inspect--issue-edit-in-flight)
          (when (functionp forge-cp-ui-update-ticket-fn)
            (funcall forge-cp-ui-update-ticket-fn tid (list :body new-body)))
          (message "forge-cp: %s task #%d on %s..."
                   (if checked-p "checking" "unchecking") (1+ idx) short-id)
          (funcall
           edit-fn repo num (list :body new-body)
           (lambda (ok err)
             (remhash tid forge-cp-inspect--issue-edit-in-flight)
             (if ok
                 (progn
                   (message "forge-cp: %s task #%d on %s"
                            (if checked-p "checked" "unchecked") (1+ idx) short-id)
                   (when (functionp forge-cp-ui-refresh-fn)
                     (funcall forge-cp-ui-refresh-fn t)))
               ;; Roll back optimistic body update on error.
               (forge-cp-inspect--apply-local-ticket-body insp-buf updated-tkt cur-body)
               (when (functionp forge-cp-ui-update-ticket-fn)
                 (funcall forge-cp-ui-update-ticket-fn tid (list :body cur-body)))
               (message "forge-cp: failed to update checklist on %s: %s"
                        short-id (or err "unknown error"))))))))))

(defun forge-cp-inspect-set-status ()
  "Transition the inspected Story (or linked Story) on GitHub Project v2."
  (interactive)
  (let ((tkt (forge-cp-inspect--current-ticket)))
    (unless tkt
      (user-error "No linked GitHub Issue Story in this Inspector view"))
    (forge-cp-ui-prompt-status-for-ticket tkt)))

(defun forge-cp-inspect-edit-body (&optional ticket)
  "Edit GitHub Issue body for TICKET (or inspected Story) in `*forge-cp-compose*'."
  (interactive)
  (let ((tkt (or ticket (forge-cp-inspect--current-ticket))))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "No GitHub Issue associated with this Story"))
    (let* ((tid (forge-cp-ticket-id tkt))
           (repo (forge-cp-ticket-repo tkt))
           (num (forge-cp-ticket-number tkt))
           (short-id (or (forge-cp-ticket-short-id tkt) tid))
           (cached (gethash (forge-cp-inspect--ticket-cache-key tkt)
                            forge-cp-inspect--cache))
           (known-body (or (and cached (plist-get cached :ok) (plist-get cached :body))
                           (forge-cp-ticket-body tkt)))
           (edit-fn (or forge-cp-inspect-edit-issue-fn
                        #'forge-cp-github-edit-issue-async))
           (open-editor
            (lambda (initial-body)
              (forge-cp-compose-open
               (format "Edit Issue %s#%d body" repo num)
               t
               (lambda (new-body)
                 (message "forge-cp: updating %s body..." short-id)
                 (funcall
                  edit-fn repo num (list :body new-body)
                  (lambda (ok err)
                    (when ok
                      (when (functionp forge-cp-ui-update-ticket-fn)
                        (funcall forge-cp-ui-update-ticket-fn tid (list :body new-body))))
                    (forge-cp-inspect--after-mutation
                     ok err (format "Updated body for %s" short-id)))))
               (or initial-body "")))))
      (if (stringp known-body)
          (funcall open-editor known-body)
        (message "forge-cp: loading current body for %s..." short-id)
        (let ((fetch-fn (or forge-cp-inspect-fetch-issue-fn
                            #'forge-cp-github-fetch-issue-details-async)))
          (funcall fetch-fn repo num
                   (lambda (res)
                     (if (plist-get res :ok)
                         (funcall open-editor (or (plist-get res :body) ""))
                       (message "forge-cp: failed to load %s body: %s"
                                short-id (or (plist-get res :error) "unknown error"))))))))))

(defun forge-cp-inspect-edit-labels (&optional ticket)
  "Edit GitHub Issue labels for TICKET (or inspected Story)."
  (interactive)
  (let ((tkt (or ticket (forge-cp-inspect--current-ticket))))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "No GitHub Issue associated with this Story"))
    (let* ((tid (forge-cp-ticket-id tkt))
           (repo (forge-cp-ticket-repo tkt))
           (num (forge-cp-ticket-number tkt))
           (short-id (or (forge-cp-ticket-short-id tkt) tid))
           (cached (gethash (forge-cp-inspect--ticket-cache-key tkt)
                            forge-cp-inspect--cache))
           (cur-labels (if (and cached (plist-member cached :labels))
                           (plist-get cached :labels)
                         (forge-cp-ticket-labels tkt)))
           (fetch-labels-fn (or forge-cp-inspect-fetch-labels-fn
                                #'forge-cp-github-fetch-repo-labels-async))
           (edit-fn (or forge-cp-inspect-edit-issue-fn
                        #'forge-cp-github-edit-issue-async)))
      (message "forge-cp: loading labels for %s..." repo)
      (funcall
       fetch-labels-fn repo
       (lambda (ok repo-labels-or-err)
         (let* ((all-candidates (cl-remove-duplicates
                                 (append (when ok repo-labels-or-err) cur-labels)
                                 :test #'equal))
                (initial (string-join (or cur-labels nil) ","))
                (picked (completing-read-multiple
                         (format "Labels for %s (comma-separated): " short-id)
                         all-candidates nil nil initial))
                (diff (forge-cp-inspect-compute-label-diff cur-labels picked))
                (add (plist-get diff :add-labels))
                (rem (plist-get diff :remove-labels)))
           (if (and (null add) (null rem))
               (message "forge-cp: labels unchanged for %s" short-id)
             (let ((final-labels
                    (cl-remove-duplicates
                     (append (cl-remove-if (lambda (l) (member l rem)) cur-labels) add)
                     :test #'equal)))
               (message "forge-cp: updating labels on %s..." short-id)
               (funcall
                edit-fn repo num (list :add-labels add :remove-labels rem)
                (lambda (edit-ok edit-err)
                  (when edit-ok
                    (when (functionp forge-cp-ui-update-ticket-fn)
                      (funcall forge-cp-ui-update-ticket-fn tid (list :labels final-labels))))
                  (forge-cp-inspect--after-mutation
                   edit-ok edit-err (format "Updated labels on %s" short-id))))))))))))

(defun forge-cp-inspect-toggle-issue-state (&optional ticket)
  "Close or reopen the GitHub Issue for TICKET (or inspected Story)."
  (interactive)
  (let ((tkt (or ticket (forge-cp-inspect--current-ticket))))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "No GitHub Issue associated with this Story"))
    (let* ((tid (forge-cp-ticket-id tkt))
           (repo (forge-cp-ticket-repo tkt))
           (num (forge-cp-ticket-number tkt))
           (short-id (or (forge-cp-ticket-short-id tkt) tid))
           (cached (gethash (forge-cp-inspect--ticket-cache-key tkt)
                            forge-cp-inspect--cache))
           (cur-state (or (and cached (plist-get cached :state))
                          (forge-cp-ticket-state tkt)
                          "OPEN"))
           (is-closed (string= (upcase cur-state) "CLOSED"))
           (target-state (if is-closed 'open 'closed))
           (target-state-str (if is-closed "OPEN" "CLOSED"))
           (verb (if is-closed "Reopen" "Close"))
           (gerund (if is-closed "reopening" "closing"))
           (past (if is-closed "Reopened" "Closed"))
           (state-fn (or forge-cp-inspect-set-issue-state-fn
                         #'forge-cp-github-set-issue-state-async)))
      (when (y-or-n-p (format "%s GitHub issue %s? " verb short-id))
        (message "forge-cp: %s %s..." gerund short-id)
        (funcall
         state-fn repo num target-state
         (lambda (ok err)
           (when ok
             (when (functionp forge-cp-ui-update-ticket-fn)
               (funcall forge-cp-ui-update-ticket-fn tid (list :state target-state-str))))
           (forge-cp-inspect--after-mutation
            ok err (format "%s %s" past short-id))))))))

;;;; Inspector Major Mode & Keymaps

(transient-define-prefix forge-cp-inspect-dispatch ()
  "Detailed command reference for `*forge-cp-inspect*'."
  [["Review, Threads & Checklist"
    ("RET" "Toggle task checkbox or open thread file:line"  forge-cp-inspect-visit-thread-location)
    ("x"   "Toggle task checkbox or resolve/unresolve thread" forge-cp-inspect-toggle-resolve)
    ("r"   "Reply to PR review thread at point"             forge-cp-inspect-reply)
    ("c"   "Add general comment to Story or PR"             forge-cp-inspect-comment)
    ("R"   "Submit PR review (Approve / Comment / Changes)" forge-cp-inspect-review)]
   ["Story Triage & Agents"
    ("s"   "Move Story between Project v2 Status columns"   forge-cp-inspect-set-status)
    ("e"   "Edit Story issue body in Markdown compose"      forge-cp-inspect-edit-body)
    ("L"   "Edit Story issue labels"                        forge-cp-inspect-edit-labels)
    ("X"   "Close or reopen Story GitHub issue"             forge-cp-inspect-toggle-issue-state)
    ("A"   "Dispatch Story / PR to Antigravity"             forge-cp-ui-send-to-antigravity)]
   ["Inspector & Navigation"
    ("]]"  "Skip forward to next section/heading at same level"    forge-cp-inspect-next-section)
    ("[["  "Skip backward to previous section/heading at same level" forge-cp-inspect-prev-section)
    ("I"   "Toggle follow-cursor preview mode"              forge-cp-inspect-toggle-follow)
    ("o"   "Open Story / PR / comment in browser"           forge-cp-inspect-browse)
    ("TAB" "Fold/unfold Inspector section"                  magit-section-toggle)
    ("gr"  "Reload details from GitHub (Emacs: `g')"       forge-cp-inspect-reload)
    ("q"   "Close Inspector pane"                           quit-window)]])

(defvar forge-cp-inspect-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map magit-section-mode-map)
    (define-key map (kbd "TAB") #'magit-section-toggle)
    (define-key map [tab]       #'magit-section-toggle)
    (define-key map [backtab]   #'magit-section-cycle-global)
    (define-key map (kbd "RET") #'forge-cp-inspect-visit-thread-location)
    (define-key map [return]    #'forge-cp-inspect-visit-thread-location)
    (define-key map (kbd "A")   #'forge-cp-ui-send-to-antigravity)
    (define-key map (kbd "s")   #'forge-cp-inspect-set-status)
    (define-key map (kbd "e")   #'forge-cp-inspect-edit-body)
    (define-key map (kbd "L")   #'forge-cp-inspect-edit-labels)
    (define-key map (kbd "X")   #'forge-cp-inspect-toggle-issue-state)
    (define-key map (kbd "r")   #'forge-cp-inspect-reply)
    (define-key map (kbd "c")   #'forge-cp-inspect-comment)
    (define-key map (kbd "x")   #'forge-cp-inspect-toggle-resolve)
    (define-key map (kbd "R")   #'forge-cp-inspect-review)
    (define-key map (kbd "o")   #'forge-cp-inspect-browse)
    (define-key map (kbd "I")   #'forge-cp-inspect-toggle-follow)
    (define-key map (kbd "]]")  #'forge-cp-inspect-next-section)
    (define-key map (kbd "[[")  #'forge-cp-inspect-prev-section)
    (define-key map (kbd "g")   #'forge-cp-inspect-reload)
    (define-key map (kbd "?")   #'forge-cp-inspect-dispatch)
    (define-key map (kbd "q")   #'quit-window)
    map)
  "Keymap for `forge-cp-inspect-mode'.")

(defun forge-cp-inspect--setup-evil-bindings ()
  "Configure Evil normal and motion bindings for `forge-cp-inspect-mode'."
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'forge-cp-inspect-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* '(normal motion) forge-cp-inspect-mode-map
      (kbd "TAB") #'magit-section-toggle
      [tab]       #'magit-section-toggle
      [backtab]   #'magit-section-cycle-global
      (kbd "za")  #'magit-section-toggle
      (kbd "zc")  #'magit-section-hide
      (kbd "zo")  #'magit-section-show
      (kbd "RET") #'forge-cp-inspect-visit-thread-location
      [return]    #'forge-cp-inspect-visit-thread-location
      (kbd "A")   #'forge-cp-ui-send-to-antigravity
      (kbd "s")   #'forge-cp-inspect-set-status
      (kbd "e")   #'forge-cp-inspect-edit-body
      (kbd "L")   #'forge-cp-inspect-edit-labels
      (kbd "X")   #'forge-cp-inspect-toggle-issue-state
      (kbd "r")   #'forge-cp-inspect-reply
      (kbd "c")   #'forge-cp-inspect-comment
      (kbd "x")   #'forge-cp-inspect-toggle-resolve
      (kbd "R")   #'forge-cp-inspect-review
      (kbd "o")   #'forge-cp-inspect-browse
      (kbd "I")   #'forge-cp-inspect-toggle-follow
      (kbd "]]")  #'forge-cp-inspect-next-section
      (kbd "[[")  #'forge-cp-inspect-prev-section
      (kbd "gr")  #'forge-cp-inspect-reload
      (kbd "?")   #'forge-cp-inspect-dispatch
      (kbd "q")   #'quit-window))
  (when (fboundp 'evil-set-command-property)
    (dolist (cmd '(forge-cp-inspect-next-section forge-cp-inspect-prev-section))
      (evil-set-command-property cmd :keep-visual t)
      (evil-set-command-property cmd :jump t))))

(with-eval-after-load 'evil
  (forge-cp-inspect--setup-evil-bindings))

(with-eval-after-load 'evil-snipe
  (when (boundp 'evil-snipe-disabled-modes)
    (add-to-list 'evil-snipe-disabled-modes 'forge-cp-inspect-mode)))

(define-derived-mode forge-cp-inspect-mode magit-section-mode "Forge-Inspect"
  "Major mode for the Right-Pane Story & PR Inspector (`*forge-cp-inspect*')."
  :group 'forge-cp
  (setq-local truncate-lines nil)
  (setq-local word-wrap t)
  (setq-local buffer-read-only t)
  (setq-local magit-section-cache-visibility t)
  ;; Prevent evil-snipe from stealing `s' in the Inspector.
  (when (and (bound-and-true-p evil-snipe-local-mode)
             (fboundp 'evil-snipe-local-mode))
    (evil-snipe-local-mode -1))
  (when (and (bound-and-true-p evil-snipe-override-local-mode)
             (fboundp 'evil-snipe-override-local-mode))
    (evil-snipe-override-local-mode -1))
  (when (bound-and-true-p display-line-numbers-mode)
    (display-line-numbers-mode -1))
  (setq-local display-line-numbers nil)
  (when (and (bound-and-true-p vi-tilde-fringe-mode)
             (fboundp 'vi-tilde-fringe-mode))
    (vi-tilde-fringe-mode -1)))

;; Register UI callbacks
(setq forge-cp-ui-inspect-fn #'forge-cp-inspect-at-point
      forge-cp-ui-toggle-follow-fn #'forge-cp-inspect-toggle-follow
      forge-cp-ui-edit-issue-body-fn #'forge-cp-inspect-edit-body
      forge-cp-ui-edit-issue-labels-fn #'forge-cp-inspect-edit-labels
      forge-cp-ui-toggle-issue-state-fn #'forge-cp-inspect-toggle-issue-state)

(provide 'forge-cp-inspect)
;;; forge-cp-inspect.el ends here
