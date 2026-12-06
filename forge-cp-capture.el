;;; forge-cp-capture.el --- Global contextual GitHub issue capture for forge-cp -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Frictionless, decoupled GitHub issue capture invocable from anywhere in
;; Doom Emacs (`SPC g n' -> `forge-cp-capture-issue') or from inside
;; `*forge-control-plane*' (`n').
;;
;; Extracts contextual location, git ref/SHA, and snippet from code buffers,
;; active regions, `hl-todo' comments, Magit/diff hunks, and compilation /
;; GitHub Actions CI log buffers.  Creates the GitHub issue with optional
;; labels, auto-adds it to Project v2 in Backlog/Todo (even on cold start
;; before `*forge-control-plane*' has been opened), optionally annotates
;; captured `hl-todo' comments (`TODO:' -> `TODO(#N):'), and returns the user
;; seamlessly to their prior buffer and workspace without launching agent
;; dispatch.

;;; Code:

(require 'cl-lib)
(require 'eieio)
(require 'magit-section)
(require 'subr-x)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-github)
(require 'forge-cp-compose)
(require 'forge-cp-triage)
(require 'forge-cp-ui)

;;;; External Declarations

(defvar hl-todo-keyword-alist)
(defvar forge-cp-ci-repo)
(defvar forge-cp-ui-capture-fn)
(defvar forge-cp-ui-store-project-meta-fn)
(defvar forge-cp-inspect--target-kind)
(defvar forge-cp-inspect--target)
(defvar forge-cp-inspect--parent-ticket)

(declare-function compilation--message->loc "compile" (msg))
(declare-function compilation--loc->file-struct "compile" (loc))
(declare-function compilation--file-struct->file-spec "compile" (fs))
(declare-function compilation--loc->line "compile" (loc))

;;;; Testable Overrides & State

(defvar forge-cp-capture-create-issue-fn nil
  "Optional override `(fn repo title body callback &optional labels)' for tests.")

(defvar forge-cp-capture-auto-add-fn nil
  "Optional override `(fn ticket &optional on-done)' for tests.")

(defvar forge-cp-capture-fetch-project-meta-fn nil
  "Optional override `(fn callback)' for cold-start Project v2 metadata fetch.")

(defvar forge-cp-capture-git-info-fn nil
  "Optional override `(fn dir)' returning git context plist for tests.")

(defvar forge-cp-capture--project-meta-fallback nil
  "Fallback Project v2 metadata plist cached on cold-start global capture.")

;;;; Git Context & Repository Discovery

(defun forge-cp-capture--run-git-sync (dir &rest args)
  "Run `git' synchronously in DIR with ARGS; return trimmed stdout or nil."
  (when (and (stringp dir) (file-directory-p dir))
    (with-temp-buffer
      (when (zerop (apply #'call-process "git" nil t nil
                          "-C" (expand-file-name dir)
                          "--no-optional-locks"
                          args))
        (let ((out (string-trim (buffer-string))))
          (unless (string-empty-p out)
            out))))))

(defun forge-cp-capture-detect-git-info (&optional dir)
  "Return git context plist for DIR (or current buffer directory).
Plist keys: `:repo' (\"owner/repo\" or nil), `:repo-root', `:branch', `:sha'."
  (let ((target-dir (or dir
                        (and buffer-file-name
                             (file-name-directory buffer-file-name))
                        default-directory)))
    (if (functionp forge-cp-capture-git-info-fn)
        (funcall forge-cp-capture-git-info-fn target-dir)
      (when-let* ((root (forge-cp-capture--run-git-sync
                         target-dir "rev-parse" "--show-toplevel")))
        (let* ((remote (forge-cp-capture--run-git-sync
                        root "remote" "get-url" "origin"))
               (repo (and remote (forge-cp-parse-github-remote remote)))
               (raw-branch (forge-cp-capture--run-git-sync
                            root "rev-parse" "--abbrev-ref" "HEAD"))
               (branch (if (equal raw-branch "HEAD") "detached" raw-branch))
               (sha (forge-cp-capture--run-git-sync
                     root "rev-parse" "--short" "HEAD")))
          (list :repo repo
                :repo-root (directory-file-name root)
                :branch branch
                :sha sha))))))

(defun forge-cp-capture--cached-worktrees ()
  "Return cached worktrees from `*forge-control-plane*', or nil."
  (when-let* ((buf (get-buffer forge-cp-buffer-name)))
    (when (buffer-live-p buf)
      (buffer-local-value 'forge-cp-ui--cached-worktrees buf))))

(defun forge-cp-capture--default-repo (&optional git-info)
  "Infer default \"owner/repo\" for the current buffer and optional GIT-INFO."
  (let ((candidate
         (cond
          ((derived-mode-p 'forge-control-plane-mode)
           (or (when-let* ((cr (forge-cp-ui--cr-at-point)))
                 (forge-cp-cr-repo cr))
               (when-let* ((tkt (forge-cp-ui--ticket-at-point)))
                 (forge-cp-ticket-repo tkt))
               (forge-cp-ui--repo-at-point)))
          ((derived-mode-p 'forge-cp-inspect-mode)
           (pcase forge-cp-inspect--target-kind
             ('cr (or (and forge-cp-inspect--target
                           (forge-cp-cr-repo forge-cp-inspect--target))
                      (and forge-cp-inspect--parent-ticket
                           (forge-cp-ticket-repo forge-cp-inspect--parent-ticket))))
             ('ticket (and forge-cp-inspect--target
                           (forge-cp-ticket-repo forge-cp-inspect--target)))))
          ((and (bound-and-true-p forge-cp-ci-repo)
                (stringp forge-cp-ci-repo))
           forge-cp-ci-repo)
          (t
           (plist-get git-info :repo)))))
    (when (and (stringp candidate) (string-match-p "/" candidate))
      candidate)))

(defun forge-cp-capture--repo-candidates (&optional default-repo)
  "Return ordered list of discovered GitHub \"owner/repo\" candidate strings.
Includes DEFAULT-REPO at the front when valid even if outside
`forge-cp-repo-directories'."
  (let* ((all-repos (forge-cp-git-list-base-repos (forge-cp-capture--cached-worktrees)))
         (gh-names (cl-remove-if-not
                    (lambda (r) (and (stringp r) (string-match-p "/" r)))
                    (mapcar #'car all-repos))))
    (if (and (stringp default-repo) (string-match-p "/" default-repo))
        (cons default-repo (delete default-repo (copy-sequence gh-names)))
      gh-names)))

;;;; Language & Path Helpers

(defun forge-cp-capture--relative-path (file-path &optional repo-root)
  "Return FILE-PATH relative to REPO-ROOT when absolute and under it."
  (when (and (stringp file-path) (not (string-empty-p file-path)))
    (if (not (file-name-absolute-p file-path))
        (replace-regexp-in-string "\\`\\./" "" file-path)
      (if (and (stringp repo-root) (not (string-empty-p repo-root)))
          (let* ((norm-root (file-name-as-directory
                             (condition-case nil
                                 (file-truename (expand-file-name repo-root))
                               (error (expand-file-name repo-root)))))
                 (norm-file (condition-case nil
                                (file-truename (expand-file-name file-path))
                              (error (expand-file-name file-path)))))
            (if (string-prefix-p norm-root norm-file)
                (substring norm-file (length norm-root))
              (file-relative-name norm-file norm-root)))
        file-path))))

(defun forge-cp-capture--fence-lang (&optional mode file-name)
  "Infer Markdown code-fence language from MODE or FILE-NAME."
  (let ((m (or mode major-mode))
        (ext (and (stringp file-name)
                  (downcase (or (file-name-extension file-name) "")))))
    (or (pcase m
          ((or 'emacs-lisp-mode 'lisp-interaction-mode) "elisp")
          ((or 'python-mode 'python-ts-mode) "python")
          ((or 'rust-mode 'rustic-mode 'rust-ts-mode) "rust")
          ((or 'go-mode 'go-ts-mode) "go")
          ((or 'typescript-mode 'typescript-ts-mode) "typescript")
          ((or 'tsx-ts-mode) "tsx")
          ((or 'js-mode 'js2-mode 'js-ts-mode 'rjsx-mode) "javascript")
          ((or 'c-mode 'c-ts-mode) "c")
          ((or 'c++-mode 'c++-ts-mode) "cpp")
          ((or 'sh-mode 'bash-ts-mode) "bash")
          ((or 'yaml-mode 'yaml-ts-mode) "yaml")
          ((or 'json-mode 'json-ts-mode) "json")
          ((or 'toml-mode 'toml-ts-mode 'conf-toml-mode) "toml")
          ((or 'sql-mode) "sql")
          ((or 'html-mode 'mhtml-mode 'web-mode) "html")
          ((or 'css-mode 'css-ts-mode) "css")
          ((or 'nix-mode 'nix-ts-mode) "nix")
          ((or 'markdown-mode 'gfm-mode) "markdown")
          ((or 'diff-mode 'magit-diff-mode 'magit-status-mode 'magit-revision-mode) "diff")
          ((or 'compilation-mode 'grep-mode) "text")
          (_ nil))
        (pcase ext
          ("el" "elisp")
          ("py" "python")
          ("rs" "rust")
          ("go" "go")
          ("ts" "typescript")
          ("tsx" "tsx")
          ((or "js" "mjs" "cjs") "javascript")
          ("jsx" "jsx")
          ((or "sh" "bash" "zsh") "bash")
          ((or "yml" "yaml") "yaml")
          ("json" "json")
          ("toml" "toml")
          ("sql" "sql")
          ("md" "markdown")
          ("nix" "nix")
          ("diff" "diff")
          ("patch" "diff")
          (_ "")))))

(defun forge-cp-capture--truncate-snippet (text &optional max-lines)
  "Clamp snippet TEXT to MAX-LINES lines.
Defaults to `forge-cp-capture-max-snippet-lines'."
  (let* ((limit (max 1 (or max-lines forge-cp-capture-max-snippet-lines 80)))
         (clean (string-trim-right (or text "") "\n"))
         (lines (split-string clean "\n")))
    (if (<= (length lines) limit)
        clean
      (concat (mapconcat #'identity (seq-take lines limit) "\n")
              (format "\n... (%d more lines truncated)" (- (length lines) limit))))))

(defun forge-cp-capture--slice-buffer-lines (start-line end-line)
  "Return text from START-LINE through END-LINE (inclusive) in current buffer."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (forward-line (max 0 (1- start-line)))
      (let ((beg (line-beginning-position)))
        (goto-char (point-min))
        (forward-line (max 0 (1- end-line)))
        (let ((end (line-end-position)))
          (buffer-substring-no-properties beg end))))))

;;;; `hl-todo' Detection & Annotation

(defun forge-cp-capture--todo-keywords ()
  "Return list of TODO keyword strings for detection."
  (let ((kws (when (and (boundp 'hl-todo-keyword-alist)
                        (listp hl-todo-keyword-alist))
               (delq nil (mapcar (lambda (entry)
                                   (when (stringp (car-safe entry))
                                     (car entry)))
                                 hl-todo-keyword-alist)))))
    (or kws forge-cp-capture-todo-keywords '("TODO" "FIXME" "BUG" "HACK"))))

(defun forge-cp-capture--todo-regexp ()
  "Build regexp matching a TODO keyword with optional scope and description."
  (format "\\<\\(%s\\)\\>\\(?:(\\([^)\n]*\\))\\)?\\(:\\)?[[:space:]]*\\(.*\\)\\'"
          (regexp-opt (forge-cp-capture--todo-keywords))))

(defun forge-cp-capture--pos-in-comment-p (pos line-beg)
  "Return non-nil if POS on line starting at LINE-BEG appears inside a comment."
  (or (nth 4 (save-excursion (syntax-ppss pos)))
      (let ((prefix (string-trim-left
                     (buffer-substring-no-properties line-beg pos))))
        (string-match-p
         "\\`\\(?:;+\\|//+\\|#+\\|--+\\|/\\*+\\|\\*+\\|%+\\|<!--\\)"
         prefix))))

(defun forge-cp-capture-detect-hl-todo (&optional pos make-marker)
  "Detect an `hl-todo' comment on the line at POS (or point).
When MAKE-MARKER is non-nil, stores a live marker in `:marker' for safe
asynchronous annotation.  Returns a plist or nil."
  (save-excursion
    (when pos (goto-char pos))
    (let* ((lbeg (line-beginning-position))
           (lend (line-end-position))
           (line-text (buffer-substring-no-properties lbeg lend))
           (re (forge-cp-capture--todo-regexp))
           (case-fold-search nil))
      (when (string-match re line-text)
        (let* ((kw-offset (match-beginning 1))
               (kw-abs (+ lbeg kw-offset)))
          (when (forge-cp-capture--pos-in-comment-p kw-abs lbeg)
            (let* ((kw (match-string 1 line-text))
                   (scope (match-string 2 line-text))
                   (has-colon (and (match-string 3 line-text) t))
                   (raw-desc (string-trim (or (match-string 4 line-text) "")))
                   ;; Strip trailing block-comment delimiters (e.g. */ or -->).
                   (desc (string-trim
                          (replace-regexp-in-string
                           "[[:space:]]*\\(?:\\*/\\|-->\\)[[:space:]]*\\'" "" raw-desc)))
                   (already-num (and (stringp scope)
                                     (string-match-p "#[0-9]+" scope)
                                     t)))
              (list :buffer (current-buffer)
                    :file buffer-file-name
                    :marker (when make-marker (copy-marker lbeg))
                    :line (line-number-at-pos lbeg)
                    :line-text line-text
                    :keyword kw
                    :scope scope
                    :has-colon has-colon
                    :text desc
                    :already-annotated already-num))))))))

(defun forge-cp-capture-annotate-todo-line (line issue-number)
  "Rewrite the first TODO keyword in LINE to include `(#ISSUE-NUMBER)'.
Returns the rewritten line string, or nil if LINE has no matching keyword.
Idempotent when `#ISSUE-NUMBER' is already present in the keyword scope."
  (when (and (stringp line) (integerp issue-number))
    (let* ((re (forge-cp-capture--todo-regexp))
           (case-fold-search nil)
           (issue-tag (format "#%d" issue-number)))
      (when (string-match re line)
        (let* ((prefix (substring line 0 (match-beginning 1)))
               (kw (match-string 1 line))
               (scope (match-string 2 line))
               (desc (or (match-string 4 line) "")))
          (cond
           ;; Already contains #N in scope: leave untouched.
           ((and (stringp scope)
                 (string-match-p (concat "\\b" (regexp-quote issue-tag) "\\b") scope))
            line)
           ;; Has existing scope like FIXME(auth): ... -> FIXME(auth, #N): ...
           ((and (stringp scope) (not (string-empty-p (string-trim scope))))
            (format "%s%s(%s, %s):%s"
                    prefix kw (string-trim scope) issue-tag
                    (if (string-empty-p desc) "" (concat " " desc))))
           ;; Standard TODO: msg or TODO msg -> TODO(#N): msg
           (t
            (format "%s%s(%s):%s"
                    prefix kw issue-tag
                    (if (string-empty-p desc) "" (concat " " desc))))))))))

(defun forge-cp-capture--release-todo-marker (todo-info)
  "Release marker held in TODO-INFO plist if live."
  (when-let* ((m (and todo-info (plist-get todo-info :marker))))
    (when (markerp m)
      (set-marker m nil))))

(defun forge-cp-capture--apply-hl-todo-annotation (todo-info issue-number)
  "Annotate the source `hl-todo' comment in TODO-INFO with ISSUE-NUMBER.
Returns non-nil if the buffer line was updated."
  (unwind-protect
      (when (and todo-info (integerp issue-number))
        (let* ((marker (plist-get todo-info :marker))
               (buf (or (and (markerp marker) (marker-buffer marker))
                        (plist-get todo-info :buffer)))
               (orig-line (plist-get todo-info :line))
               (orig-text (plist-get todo-info :line-text)))
          (when (and (buffer-live-p buf)
                     (not (buffer-local-value 'buffer-read-only buf)))
            (with-current-buffer buf
              (save-excursion
                (save-restriction
                  (widen)
                  (if (and (markerp marker) (marker-position marker))
                      (goto-char marker)
                    (goto-char (point-min))
                    (forward-line (max 0 (1- (or orig-line 1)))))
                  (let* ((lbeg (line-beginning-position))
                         (lend (line-end-position))
                         (cur-text (buffer-substring-no-properties lbeg lend))
                         (new-text (when (or (equal cur-text orig-text)
                                             (forge-cp-capture-detect-hl-todo lbeg nil))
                                     (forge-cp-capture-annotate-todo-line cur-text issue-number))))
                    (when (and new-text (not (equal new-text cur-text)))
                      (delete-region lbeg lend)
                      (insert new-text)
                      t))))))))
    (forge-cp-capture--release-todo-marker todo-info)))

;;;; Contextual Extractors (Magit Hunk, Compilation/CI Log, Region, Code)

(defun forge-cp-capture--parse-hunk-start-line (header)
  "Extract new-file start line from unified diff hunk HEADER `@@ -a,b +c,d @@'."
  (when (stringp header)
    (cond
     ((string-match "@@ -[0-9]+\\(?:,[0-9]+\\)? \\+\\([0-9]+\\)" header)
      (string-to-number (match-string 1 header)))
     ((string-match "@@ -\\([0-9]+\\)" header)
      (string-to-number (match-string 1 header)))
     (t nil))))

(defun forge-cp-capture--find-magit-section-by-type (sec types)
  "Walk up from Magit section SEC to find a section whose `type' is in TYPES."
  (let ((cur sec))
    (while (and cur
                (not (memq (ignore-errors (oref cur type)) types)))
      (setq cur (ignore-errors (oref cur parent))))
    cur))

(defun forge-cp-capture--extract-magit-hunk (git-info)
  "Extract diff hunk context from a Magit or `diff-mode' buffer, or nil."
  (let ((repo-root (plist-get git-info :repo-root))
        (branch (plist-get git-info :branch))
        (sha (plist-get git-info :sha)))
    (cond
     ;; 1. Magit section-based buffer (magit-status, magit-diff, magit-revision)
     ((and (bound-and-true-p magit-root-section)
           (magit-current-section))
      (let* ((cur (magit-current-section))
             (hunk-sec (forge-cp-capture--find-magit-section-by-type cur '(hunk)))
             (file-sec (forge-cp-capture--find-magit-section-by-type cur '(file))))
        (when (or hunk-sec file-sec)
          (let* ((raw-file (and file-sec (ignore-errors (oref file-sec value))))
                 (file-str (when (stringp raw-file)
                             (forge-cp-capture--relative-path raw-file repo-root)))
                 (target-sec (or hunk-sec file-sec))
                 (sec-start (oref target-sec start))
                 (sec-end (oref target-sec end))
                 (header-line (save-excursion
                                (goto-char sec-start)
                                (buffer-substring-no-properties
                                 (line-beginning-position) (line-end-position))))
                 (hunk-line (or (forge-cp-capture--parse-hunk-start-line header-line)
                                (let ((slot 'to-range))
                                  (when-let* ((to-range
                                               (and hunk-sec
                                                    (slot-boundp hunk-sec slot)
                                                    (ignore-errors
                                                      (slot-value hunk-sec slot)))))
                                    (car-safe to-range)))))
                 (raw-snippet (if (use-region-p)
                                  (buffer-substring-no-properties (region-beginning) (region-end))
                                (buffer-substring-no-properties sec-start sec-end))))
            (list :kind 'magit-hunk
                  :file file-str
                  :line hunk-line
                  :end-line nil
                  :branch branch
                  :sha sha
                  :lang "diff"
                  :snippet (forge-cp-capture--truncate-snippet raw-snippet)
                  :suggested-title nil
                  :hl-todo-info nil)))))
     ;; 2. Plain `diff-mode' buffer fallback
     ((derived-mode-p 'diff-mode)
      (save-excursion
        (let* ((hunk-beg (or (when (save-excursion
                                     (beginning-of-line)
                                     (looking-at-p "^@@ "))
                               (line-beginning-position))
                             (save-excursion
                               (when (re-search-backward "^@@ " nil t)
                                 (match-beginning 0)))))
               (hunk-end (when hunk-beg
                           (save-excursion
                             (goto-char hunk-beg)
                             (forward-line 1)
                             (if (re-search-forward "^\\(?:@@ \\|diff --git \\|--- \\|\\+\\+\\+ \\)" nil t)
                                 (match-beginning 0)
                               (point-max)))))
               (file-str (save-excursion
                           (when (re-search-backward "^\\+\\+\\+ \\(?:b/\\)?\\([^\t\n]+\\)" nil t)
                             (let ((f (string-trim (match-string-no-properties 1))))
                               (unless (equal f "/dev/null") f))))))
          (when hunk-beg
            (let* ((hdr (save-excursion
                          (goto-char hunk-beg)
                          (buffer-substring-no-properties
                           (line-beginning-position) (line-end-position))))
                   (hunk-line (forge-cp-capture--parse-hunk-start-line hdr))
                   (raw-snippet (if (use-region-p)
                                    (buffer-substring-no-properties (region-beginning) (region-end))
                                  (buffer-substring-no-properties hunk-beg hunk-end))))
              (list :kind 'magit-hunk
                    :file file-str
                    :line hunk-line
                    :end-line nil
                    :branch branch
                    :sha sha
                    :lang "diff"
                    :snippet (forge-cp-capture--truncate-snippet raw-snippet)
                    :suggested-title nil
                    :hl-todo-info nil)))))))))

(defun forge-cp-capture--extract-compilation-locus ()
  "Extract `(FILE . LINE)' from compilation error at point, or nil."
  (or
   ;; 1. Structured compilation-mode text property
   (when-let* ((msg (get-text-property (point) 'compilation-message)))
     (ignore-errors
       (let* ((loc (compilation--message->loc msg))
              (fs (and loc (compilation--loc->file-struct loc)))
              (fspec (and fs (compilation--file-struct->file-spec fs)))
              (file (car-safe fspec))
              (dir (cadr fspec))
              (line (and loc (compilation--loc->line loc))))
         (when (stringp file)
           (cons (if (and (stringp dir) (not (file-name-absolute-p file)))
                     (expand-file-name file dir)
                   file)
                 line)))))
   ;; 2. Generic `path/to/file.ext:123' pattern on current line
   (let ((line-str (buffer-substring-no-properties
                    (line-beginning-position) (line-end-position))))
     (when (string-match
            "\\([A-Za-z0-9_./-]+\\.[A-Za-z0-9_]+\\):\\([0-9]+\\)\\(?::[0-9]+\\)?"
            line-str)
       (cons (match-string 1 line-str)
             (string-to-number (match-string 2 line-str)))))))

(defun forge-cp-capture--extract-compilation (git-info)
  "Extract error locus and log snippet from compilation or CI log buffer."
  (let* ((repo-root (plist-get git-info :repo-root))
         (branch (plist-get git-info :branch))
         (sha (plist-get git-info :sha))
         (locus (forge-cp-capture--extract-compilation-locus))
         (loc-file (and locus
                        (forge-cp-capture--relative-path (car locus) repo-root)))
         (loc-line (cdr locus))
         (cur-line (line-number-at-pos))
         (radius (max 1 (or forge-cp-capture-log-context-lines 10)))
         (max-line (line-number-at-pos (point-max)))
         (raw-snippet
          (if (use-region-p)
              (buffer-substring-no-properties (region-beginning) (region-end))
            (forge-cp-capture--slice-buffer-lines
             (max 1 (- cur-line radius))
             (min max-line (+ cur-line radius))))))
    (list :kind 'compilation
          :file (or loc-file (buffer-name))
          :line (or loc-line cur-line)
          :end-line nil
          :branch branch
          :sha sha
          :lang "text"
          :snippet (forge-cp-capture--truncate-snippet raw-snippet)
          :suggested-title nil
          :hl-todo-info nil)))

(defun forge-cp-capture-extract-context (&optional git-info make-marker)
  "Extract contextual capture plist from the current buffer.
Optional GIT-INFO overrides `forge-cp-capture-detect-git-info'.
When MAKE-MARKER is non-nil, stores a live marker for `hl-todo' rewriting.
Returns plist with `:kind', `:file', `:line', `:end-line', `:branch', `:sha',
`:lang', `:snippet', `:suggested-title', and `:hl-todo-info'."
  (cond
   ((derived-mode-p 'forge-control-plane-mode 'forge-cp-inspect-mode)
    (list :kind 'none))
   (t
    (let* ((info (or git-info (forge-cp-capture-detect-git-info)))
           (repo-root (plist-get info :repo-root))
           (branch (plist-get info :branch))
           (sha (plist-get info :sha)))
      (cond
       ;; 1. Magit / diff buffer
       ((and (derived-mode-p 'magit-diff-mode 'magit-status-mode
                             'magit-revision-mode 'diff-mode)
             (forge-cp-capture--extract-magit-hunk info)))
       ;; 2. Compilation / grep / CI log buffer
       ((or (derived-mode-p 'compilation-mode 'grep-mode)
            (string-prefix-p "*forge-cp-ci:" (buffer-name)))
        (forge-cp-capture--extract-compilation info))
       ;; 3. Active region in any code/text buffer
       ((use-region-p)
        (let* ((beg (region-beginning))
               (end (region-end))
               (start-line (line-number-at-pos beg))
               (end-line (save-excursion
                           (goto-char end)
                           (if (and (> end beg) (bolp))
                               (max start-line (1- (line-number-at-pos)))
                             (line-number-at-pos))))
               (file-str (if buffer-file-name
                             (forge-cp-capture--relative-path buffer-file-name repo-root)
                           (buffer-name)))
               (lang (forge-cp-capture--fence-lang major-mode buffer-file-name))
               (todo-info (forge-cp-capture-detect-hl-todo beg make-marker))
               (raw (buffer-substring-no-properties beg end)))
          (list :kind 'region
                :file file-str
                :line start-line
                :end-line (when (/= start-line end-line) end-line)
                :branch branch
                :sha sha
                :lang lang
                :snippet (forge-cp-capture--truncate-snippet raw)
                :suggested-title (when (and todo-info
                                            (not (string-empty-p (plist-get todo-info :text))))
                                   (plist-get todo-info :text))
                :hl-todo-info todo-info)))
       ;; 4. `hl-todo' comment at point
       ((let ((todo-info (forge-cp-capture-detect-hl-todo (point) make-marker)))
          (when todo-info
            (let* ((cur-line (plist-get todo-info :line))
                   (radius (max 1 (or forge-cp-capture-context-lines 5)))
                   (max-line (line-number-at-pos (point-max)))
                   (file-str (if buffer-file-name
                                 (forge-cp-capture--relative-path buffer-file-name repo-root)
                               (buffer-name)))
                   (lang (forge-cp-capture--fence-lang major-mode buffer-file-name))
                   (raw (forge-cp-capture--slice-buffer-lines
                         (max 1 (- cur-line radius))
                         (min max-line (+ cur-line radius))))
                   (desc (plist-get todo-info :text)))
              (list :kind 'hl-todo
                    :file file-str
                    :line cur-line
                    :end-line nil
                    :branch branch
                    :sha sha
                    :lang lang
                    :snippet (forge-cp-capture--truncate-snippet raw)
                    :suggested-title (unless (string-empty-p desc) desc)
                    :hl-todo-info todo-info)))))
       ;; 5. Plain file-backed code buffer
       (buffer-file-name
        (let* ((cur-line (line-number-at-pos))
               (radius (max 1 (or forge-cp-capture-context-lines 5)))
               (max-line (line-number-at-pos (point-max)))
               (file-str (forge-cp-capture--relative-path buffer-file-name repo-root))
               (lang (forge-cp-capture--fence-lang major-mode buffer-file-name))
               (raw (forge-cp-capture--slice-buffer-lines
                     (max 1 (- cur-line radius))
                     (min max-line (+ cur-line radius)))))
          (list :kind 'code
                :file file-str
                :line cur-line
                :end-line nil
                :branch branch
                :sha sha
                :lang lang
                :snippet (forge-cp-capture--truncate-snippet raw)
                :suggested-title nil
                :hl-todo-info nil)))
       ;; 6. Non-file buffer without region/todo
       (t
        (list :kind 'none)))))))

;;;; Markdown Formatting

(defun forge-cp-capture--safe-fence (snippet)
  "Return a Markdown backtick fence string longer than any run in SNIPPET."
  (let ((max-run 2)
        (pos 0))
    (while (string-match "`+" (or snippet "") pos)
      (setq max-run (max max-run (- (match-end 0) (match-beginning 0)))
            pos (match-end 0)))
    (make-string (1+ max-run) ?`)))

(defun forge-cp-capture-format-context (ctx)
  "Format context plist CTX as pre-populated Markdown for `*forge-cp-compose*'."
  (let ((kind (plist-get ctx :kind)))
    (if (or (null ctx) (null kind) (eq kind 'none))
        ""
      (let* ((file (plist-get ctx :file))
             (line (plist-get ctx :line))
             (end-line (plist-get ctx :end-line))
             (branch (plist-get ctx :branch))
             (sha (plist-get ctx :sha))
             (lang (or (plist-get ctx :lang) ""))
             (snippet (string-trim-right (or (plist-get ctx :snippet) "") "\n"))
             (loc (cond
                   ((and file line end-line (/= line end-line))
                    (format "%s:%d-%d" file line end-line))
                   ((and file line)
                    (format "%s:%d" file line))
                   (file file)
                   (t nil)))
             (ref (cond
                   ((and branch sha) (format "`%s` @ `%s`" branch sha))
                   (sha (format "`%s`" sha))
                   (branch (format "`%s`" branch))
                   (t nil)))
             (parts (list "" "" "### Context")))
        (when loc
          (push (format "- **Location:** `%s`" loc) parts))
        (when ref
          (push (format "- **Ref:** %s" ref) parts))
        (unless (string-empty-p snippet)
          (let ((fence (forge-cp-capture--safe-fence snippet)))
            (push "" parts)
            (push (concat fence lang) parts)
            (push snippet parts)
            (push fence parts)))
        (concat (mapconcat #'identity (nreverse parts) "\n") "\n")))))

;;;; Cold-Start Project v2 Auto-Add & Submission

(defun forge-cp-capture--project-meta-complete-p (meta)
  "Return non-nil if META plist contains Project v2 ID, Status field, and options."
  (and meta
       (plist-get meta :project-id)
       (plist-get meta :status-field-id)
       (plist-get meta :status-options)
       t))

(defun forge-cp-capture--store-project-meta (meta)
  "Persist fetched Project v2 META into `forge-cp' cache and local fallback."
  (setq forge-cp-capture--project-meta-fallback meta)
  (when (functionp forge-cp-ui-store-project-meta-fn)
    (funcall forge-cp-ui-store-project-meta-fn meta)))

(defun forge-cp-capture--auto-add-ticket (ticket &optional on-done)
  "Auto-add newly captured TICKET to Project v2 in Todo/Backlog.
On cold start (when `*forge-control-plane*' has not synced yet), fetches
lightweight Project v2 metadata first before adding the item."
  (cond
   ((functionp forge-cp-capture-auto-add-fn)
    (funcall forge-cp-capture-auto-add-fn ticket on-done))
   ((not forge-cp-auto-add-created-issues)
    (when (functionp on-done) (funcall on-done nil nil))
    nil)
   (t
    (let ((meta (or (let ((m (forge-cp-triage--project-meta)))
                      (when (forge-cp-capture--project-meta-complete-p m) m))
                    (when (forge-cp-capture--project-meta-complete-p
                           forge-cp-capture--project-meta-fallback)
                      forge-cp-capture--project-meta-fallback))))
      (if meta
          (let ((forge-cp-ui-project-meta-fn (lambda () meta)))
            (forge-cp-triage-auto-add-ticket-to-project ticket on-done))
        (let ((fetch-fn (or forge-cp-capture-fetch-project-meta-fn
                            #'forge-cp-github-fetch-project-meta-async)))
          (funcall
           fetch-fn
           (lambda (res)
             (if (and (plist-get res :ok)
                      (forge-cp-capture--project-meta-complete-p res))
                 (let ((fresh-meta
                        (list :project-id (plist-get res :project-id)
                              :project-title (plist-get res :project-title)
                              :project-url (plist-get res :project-url)
                              :status-field-id (plist-get res :status-field-id)
                              :status-options (plist-get res :status-options))))
                   (forge-cp-capture--store-project-meta fresh-meta)
                   (let ((forge-cp-ui-project-meta-fn (lambda () fresh-meta)))
                     (forge-cp-triage-auto-add-ticket-to-project ticket on-done)))
               (when (plist-get res :scope-error-p)
                 (forge-cp-triage--surface-project-notice (plist-get res :error)))
               (when (functionp on-done)
                 (funcall on-done nil (plist-get res :error))))))))))))

(defun forge-cp-capture--prompt-labels (&optional default-labels)
  "Prompt for optional issue labels / type via `completing-read-multiple'."
  (let* ((choices (delete-dups
                   (append (copy-sequence default-labels)
                           (copy-sequence forge-cp-capture-issue-types))))
         (raw (completing-read-multiple
               "Labels / type (optional, comma-separated, RET to skip): "
               choices nil nil)))
    (forge-cp-github--normalize-labels raw)))

(defun forge-cp-capture--maybe-annotate-hl-todo (todo-info ticket force-annotate)
  "Optionally annotate source `hl-todo' comment in TODO-INFO for TICKET."
  (when todo-info
    (let ((num (and ticket (forge-cp-ticket-number ticket))))
      (cond
       ((or (null num) (plist-get todo-info :already-annotated))
        (forge-cp-capture--release-todo-marker todo-info))
       ((or force-annotate (eq forge-cp-capture-annotate-hl-todo t))
        (when (forge-cp-capture--apply-hl-todo-annotation todo-info num)
          (message "forge-cp: annotated %s comment with #%d"
                   (or (plist-get todo-info :keyword) "TODO") num)))
       ((eq forge-cp-capture-annotate-hl-todo 'ask)
        (if (y-or-n-p (format "Annotate %s comment with #%d? "
                              (or (plist-get todo-info :keyword) "TODO") num))
            (when (forge-cp-capture--apply-hl-todo-annotation todo-info num)
              (message "forge-cp: annotated %s comment with #%d"
                       (or (plist-get todo-info :keyword) "TODO") num))
          (forge-cp-capture--release-todo-marker todo-info)))
       (t
        (forge-cp-capture--release-todo-marker todo-info))))))

;;;; Interactive Entry Points

;;;###autoload
(defun forge-cp-capture-issue (&optional force-annotate)
  "Capture a new GitHub issue from any Doom buffer or `*forge-control-plane*'.
Pre-fills contextual `file:line', git ref/SHA, and snippet when invoked from
a code buffer, active region, `hl-todo' comment, Magit diff hunk, or
compilation/CI log buffer.

Creates the issue with optional labels, auto-adds it to GitHub Project v2 in
Todo/Backlog, refreshes cache, and returns to the prior buffer/workspace
without launching Antigravity dispatch.  When FORCE-ANNOTATE is non-nil,
automatically rewrites a captured `hl-todo' comment (`TODO:' -> `TODO(#N):')."
  (interactive "P")
  (let* ((in-cp-p (derived-mode-p 'forge-control-plane-mode 'forge-cp-inspect-mode))
         (git-info (unless in-cp-p (forge-cp-capture-detect-git-info)))
         (ctx (forge-cp-capture-extract-context git-info t))
         (todo-info (plist-get ctx :hl-todo-info))
         (default-repo (forge-cp-capture--default-repo git-info))
         (candidates (forge-cp-capture--repo-candidates default-repo)))
    (unless candidates
      (forge-cp-capture--release-todo-marker todo-info)
      (user-error "No GitHub repositories discovered in %S" forge-cp-repo-directories))
    (let ((completed-setup nil))
      (unwind-protect
          (let* ((def (or (and default-repo (member default-repo candidates) default-repo)
                          (car candidates)))
                 (chosen-repo (completing-read
                               "Capture issue in repo: "
                               candidates nil t nil nil def))
                 (suggested-title (or (plist-get ctx :suggested-title) ""))
                 (title (string-trim
                         (read-string (format "Issue title (%s): " chosen-repo)
                                      suggested-title))))
            (when (string-empty-p title)
              (user-error "Issue title cannot be empty"))
            (let* ((labels (forge-cp-capture--prompt-labels))
                   (initial-body (forge-cp-capture-format-context ctx))
                   (label-suffix (if labels
                                     (format " [%s]" (string-join labels ", "))
                                   ""))
                   (display-mode (if in-cp-p 'right-pane 'global))
                   (submitted nil))
              (setq completed-setup t)
              (forge-cp-compose-open
               (format "Capture Issue (%s%s): %s" chosen-repo label-suffix title)
               t
               (lambda (body)
                 (setq submitted t)
                 (message "forge-cp: creating issue in %s..." chosen-repo)
                 (let ((create-fn (or forge-cp-capture-create-issue-fn
                                      #'forge-cp-github-create-issue-async)))
                   (funcall
                    create-fn chosen-repo title body
                    (lambda (ok ticket-or-err)
                      (if (not ok)
                          (progn
                            (forge-cp-capture--release-todo-marker todo-info)
                            (message "forge-cp: failed to create issue: %s" ticket-or-err))
                        (let ((tkt ticket-or-err))
                          (message "forge-cp: created %s — %s"
                                   (forge-cp-ticket-id tkt)
                                   (forge-cp-ticket-title tkt))
                          (forge-cp-capture--maybe-annotate-hl-todo
                           todo-info tkt (and force-annotate t))
                          (forge-cp-capture--auto-add-ticket
                           tkt
                           (lambda (added-ok _err)
                             (when (and (not added-ok)
                                        (functionp forge-cp-ui-refresh-fn)
                                        (get-buffer forge-cp-buffer-name))
                               (funcall forge-cp-ui-refresh-fn t)))))))
                    labels)))
               initial-body
               display-mode)
              ;; Ensure marker is released if compose buffer is canceled/killed without submitting.
              (when todo-info
                (when-let* ((cbuf (get-buffer forge-cp-compose-buffer-name)))
                  (with-current-buffer cbuf
                    (add-hook 'kill-buffer-hook
                              (lambda ()
                                (unless submitted
                                  (forge-cp-capture--release-todo-marker todo-info)))
                              nil t))))))
        (unless completed-setup
          (forge-cp-capture--release-todo-marker todo-info))))))

;;;###autoload
(defun forge-cp-capture-hl-todo ()
  "Capture the `hl-todo' comment at point as a GitHub issue and annotate it.
Rewrites the source comment (`TODO:' -> `TODO(#N):') automatically once the
GitHub issue is created."
  (interactive)
  (unless (forge-cp-capture-detect-hl-todo (point) nil)
    (user-error "No TODO/FIXME comment found on the current line"))
  (forge-cp-capture-issue t))

;; Register UI callback
(setq forge-cp-ui-capture-fn #'forge-cp-capture-issue)

(provide 'forge-cp-capture)
;;; forge-cp-capture.el ends here
