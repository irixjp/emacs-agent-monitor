;;; agent-monitor-dashboard.el --- Dashboard UI for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Provides a card-style dashboard showing all AI agent sessions.

;;; Code:

(require 'cl-lib)
(require 'agent-monitor-data)
(require 'agent-monitor-notify)

(defvar agent-monitor-refresh-interval)
;; Defined below; the keybinding hints look their keys up in them.
(defvar agent-monitor-dashboard-mode-map)
(defvar agent-monitor-prompt-mode-map)
(defvar agent-monitor-reply-keys-mode-map)
(defvar agent-monitor-detail-mode-map)
(declare-function agent-monitor-resume "agent-monitor-resume")
(declare-function agent-monitor-launch "agent-monitor-launch")
(declare-function gfm-view-mode "markdown-mode")
(declare-function markdown-next-visible-heading "markdown-mode")
(declare-function markdown-previous-visible-heading "markdown-mode")
(declare-function magit-status "magit-status")
(defvar markdown-mode-hook)
(defvar gfm-mode-hook)
(defvar gfm-view-mode-hook)

(defface agent-monitor-status-busy
  '((t :foreground "orange" :weight bold))
  "Face for busy agent instances."
  :group 'agent-monitor)

(defface agent-monitor-status-idle
  '((t :foreground "green" :weight bold))
  "Face for idle agent instances."
  :group 'agent-monitor)

(defface agent-monitor-status-asking
  '((t :foreground "red" :weight bold :inverse-video t))
  "Face for agent instances waiting for user input."
  :group 'agent-monitor)

(defface agent-monitor-status-done
  '((t :foreground "deep sky blue" :weight bold))
  "Face for agent instances that finished a turn the user has not acted on."
  :group 'agent-monitor)

(defface agent-monitor-status-error
  '((t :foreground "red" :weight bold))
  "Face for agent instances that reported an error."
  :group 'agent-monitor)

(defcustom agent-monitor-dashboard-tick-interval 10
  "Seconds between updates of the elapsed times, or nil to disable.
Each update rewrites only the elapsed-time labels, and only while the
dashboard is shown on a visible frame.  State changes redraw at once
regardless of this interval."
  :type '(choice (integer :tag "Seconds") (const :tag "Disabled" nil))
  :group 'agent-monitor)

(defcustom agent-monitor-dashboard-activity-interval 2
  "Seconds between re-reads of provider activity (Codex's hook record).
Runs only while the dashboard is visible and a session whose provider
supplies activity is BUSY or ASKING.  nil disables it."
  :type '(choice (number :tag "Seconds") (const :tag "Disabled" nil))
  :group 'agent-monitor)

(defvar agent-monitor-dashboard--activity-timer nil
  "Timer that re-reads provider activity.")

(defcustom agent-monitor-dashboard-compact t
  "When non-nil, show each field of a card on one line, for small windows.
Text that does not fit is cut.  When nil, the prompt, what the agent
is doing, and its reply take a few lines each.  `v' toggles this in
the dashboard."
  :type 'boolean
  :group 'agent-monitor)

(defcustom agent-monitor-dashboard-stale-after nil
  "Seconds of IDLE after which a session collapses into a summary line.
nil, the default, keeps every session visible.  `i' toggles showing
the collapsed sessions."
  :type '(choice (integer :tag "Seconds") (const :tag "Never" nil))
  :group 'agent-monitor)

(defcustom agent-monitor-dashboard-type-icons
  '(("claude" . "\uec82") ("codex" . "\uec81") ("agy" . "\uf1a0"))
  "Icons that tell the agents apart on the first line of each card.
An alist of session type -> string, shown before the type.  The
defaults are Nerd Fonts glyphs: nf-cod-claude and nf-cod-openai, which
Nerd Fonts 3.5.1 has and 3.4.0 does not, and nf-fa-google.  An icon is
left out when Emacs has no font for one of its characters.  nil shows
no icons.
The icon of type TYPE has the face `agent-monitor-icon-TYPE', if there
is one."
  :type '(alist :key-type (string :tag "Session type")
                :value-type (string :tag "Icon"))
  :group 'agent-monitor)

(defface agent-monitor-card-asking
  '((((background dark)) :background "#3a2f05")
    (t :background "#fff3cc"))
  "Background of cards waiting on the user."
  :group 'agent-monitor)

(defvar-local agent-monitor-dashboard--show-stale nil
  "Non-nil to show sessions that have been IDLE for a long time.")

(defcustom agent-monitor-dashboard-osc-debounce 0.3
  "Seconds to gather OSC 7501 status changes before one redraw."
  :type 'number
  :group 'agent-monitor)

(defface agent-monitor-no-buffer
  '((t :foreground "gray50"))
  "Face for sessions with no linked terminal buffer."
  :group 'agent-monitor)

(defface agent-monitor-session-name
  '((t :weight bold))
  "Face for session name."
  :group 'agent-monitor)

(defface agent-monitor-label
  '((t :foreground "gray60"))
  "Face for field labels."
  :group 'agent-monitor)

(defface agent-monitor-separator
  '((t :foreground "gray40"))
  "Face for separators between sessions."
  :group 'agent-monitor)

(defface agent-monitor-context-low
  '((t :foreground "DodgerBlue"))
  "Face for a context under 200K tokens."
  :group 'agent-monitor)

(defface agent-monitor-context-mid
  '((t :foreground "dark goldenrod"))
  "Face for a context of 200K to under 300K tokens."
  :group 'agent-monitor)

(defface agent-monitor-context-high
  '((t :foreground "gold" :weight bold))
  "Face for a context of 300K to under 400K tokens."
  :group 'agent-monitor)

(defface agent-monitor-context-very-high
  '((t :foreground "dark red" :weight bold))
  "Face for a context of 400K to under 600K tokens."
  :group 'agent-monitor)

(defface agent-monitor-context-critical
  '((t :foreground "red3" :weight bold))
  "Face for a context of 600K tokens or more."
  :group 'agent-monitor)

(defface agent-monitor-unread
  '((t :foreground "gold" :weight bold))
  "Face for the mark of a session that entered its state unseen: yellow."
  :group 'agent-monitor)

(defface agent-monitor-icon-claude
  '((t :foreground "#D97757"))
  "Face for the icon of Claude Code sessions: Claude's orange."
  :group 'agent-monitor)

(defface agent-monitor-icon-codex
  '((t :foreground "#10A37F"))
  "Face for the icon of Codex sessions: OpenAI's green."
  :group 'agent-monitor)

(defface agent-monitor-icon-agy
  '((t :foreground "#4285F4"))
  "Face for the icon of agy sessions: Google's blue."
  :group 'agent-monitor)

(defface agent-monitor-help-key
  '((t :inherit agent-monitor-label :weight bold))
  "Face for key names in the keybinding hint line."
  :group 'agent-monitor)

(defvar agent-monitor-dashboard-keybinding-hint
  '(((agent-monitor-goto-buffer . "Open")
     (agent-monitor-goto-buffer-other-window . "Other Win")
     (agent-monitor-open-dired . "Dired")
     (agent-monitor-show-detail . "Detail"))
    ((agent-monitor-dashboard-revert . "Refresh")
     ((agent-monitor-next-session agent-monitor-prev-session) . "Next/Prev")
     (quit-window . "Quit")
     (agent-monitor-show-keys . "Help"))
    ((agent-monitor-dashboard-toggle-quiet-idle . "Quiet idle")
     (agent-monitor-dashboard-toggle-compact . "Compact/Full")
     (agent-monitor-resume . "Resume")
     (agent-monitor-launch . "New"))
    ((agent-monitor-send-prompt . "Send")
     (agent-monitor-show-reply . "Reply")
     (agent-monitor-open-magit . "Magit")
     (agent-monitor-interrupt . "Stop")))
  "Rows of the keybinding hint shown at the top of the dashboard.
Each row is a list of (COMMANDS . DESCRIPTION), rendered on its own
line, since agent-monitor is meant to be used in narrow windows.
COMMANDS is a command or a list of them; their keys are looked up in
`agent-monitor-dashboard-mode-map' and joined with \"/\".  An entry
with a command bound to no key is left out, so the hint follows the
keymap.")

(defvar agent-monitor-dashboard--sessions nil
  "Current list of sessions displayed in the dashboard.")

(defvar agent-monitor-dashboard--timer nil
  "Refresh timer for the dashboard.")

(defvar agent-monitor-dashboard--tick-timer nil
  "Timer that redraws elapsed times.")

(defvar agent-monitor-dashboard--osc-timer nil
  "Pending debounced redraw after OSC 7501 changes.")

(defvar agent-monitor-dashboard--osc-unknown-buffer nil
  "Non-nil when a changed terminal buffer belongs to no displayed session.")

(defun agent-monitor-dashboard--status-text (status)
  "Return display text for STATUS string."
  (cond
   ((equal status "waiting") "ASKING")
   ((equal status "busy") "BUSY")
   ((equal status "running") "RUNNING")
   ((equal status "idle") "IDLE")
   ((equal status "done") "DONE")
   ((equal status "error") "ERROR")
   (t (upcase (or status "?")))))

(defun agent-monitor-dashboard--status-name (status &optional estimated)
  "Return display text for STATUS, with a question mark if ESTIMATED.
ESTIMATED non-nil means STATUS is guessed from the agent's data, as no
OSC 7501 report sets it."
  (concat (agent-monitor-dashboard--status-text status) (if estimated "?" "")))

(defun agent-monitor-dashboard--estimated-p (session)
  "Return non-nil if SESSION's status, as last drawn, is a guess.
That is, no OSC 7501 report set it, and the agent's data gave it."
  (and (not (agent-monitor-session-reported session))
       (agent-monitor-session-estimated session)
       t))

(defun agent-monitor-dashboard--status-face (status)
  "Return the face for STATUS string."
  (cond
   ((equal status "waiting") 'agent-monitor-status-asking)
   ((equal status "busy") 'agent-monitor-status-busy)
   ((equal status "running") 'agent-monitor-status-busy)
   ((equal status "idle") 'agent-monitor-status-idle)
   ((equal status "done") 'agent-monitor-status-done)
   ((equal status "error") 'agent-monitor-status-error)
   (t 'default)))

(defun agent-monitor-dashboard--status-sort-priority (status &optional unread)
  "Return the display sort priority for STATUS.
Lower values are shown first: ASKING, then any other session entered
unseen (UNREAD non-nil), then DONE, IDLE, BUSY/RUNNING, and any other
status last."
  (cond
   ((equal status "waiting") 0)
   (unread 1)
   ((equal status "done") 2)
   ((equal status "idle") 3)
   ((equal status "busy") 4)
   ((equal status "running") 4)
   (t 5)))

(defun agent-monitor-dashboard--unread-p (session)
  "Return non-nil if SESSION's agent entered its state unseen."
  (agent-monitor-notify-unread-p (agent-monitor-session-vterm-buffer session)))

(defun agent-monitor-dashboard--format-elapsed (since)
  "Return elapsed time from SINCE as M:SS or H:MM:SS, or nil."
  (when since
    (let* ((secs (max 0 (floor (- (float-time) since))))
           (h (/ secs 3600))
           (m (/ (% secs 3600) 60))
           (s (% secs 60)))
      (if (> h 0)
          (format "%d:%02d:%02d" h m s)
        (format "%d:%02d" m s)))))

(defun agent-monitor-dashboard--status-label (status since &optional progress estimated)
  "Return \"[STATUS PROGRESS% ELAPSED]\" text for STATUS that began at SINCE.
PROGRESS, a percentage, is left out when nil.  With ESTIMATED non-nil,
STATUS is a guess, shown with a question mark."
  (let ((elapsed (agent-monitor-dashboard--format-elapsed since)))
    (format "[%s%s%s]" (agent-monitor-dashboard--status-name status estimated)
            (if progress (format " %d%%" progress) "")
            (if elapsed (concat " " elapsed) ""))))

(defun agent-monitor-dashboard--label-string (status since face &optional progress estimated)
  "Return the status label for STATUS that began at SINCE, shown in FACE.
PROGRESS is the percentage done, or nil.  ESTIMATED non-nil marks STATUS
as a guess; a guessed status has no SINCE.  A label with an elapsed time
carries SINCE, STATUS, and PROGRESS as text properties so
`agent-monitor-dashboard--update-elapsed' can rewrite it in place."
  (let ((label (propertize (agent-monitor-dashboard--status-label
                            status since progress estimated)
                           'face face)))
    (when since
      (add-text-properties 0 (length label)
                           (list 'agent-monitor-since since 'agent-monitor-status status
                                 'agent-monitor-progress progress)
                           label))
    label))

(defun agent-monitor-dashboard--update-elapsed ()
  "Rewrite only the elapsed-time labels in the current buffer.
Labels whose text is unchanged are left alone, so a tick that changes
nothing modifies nothing."
  (let ((inhibit-read-only t)
        (pos (point-min)))
    (save-excursion
      (while (setq pos (text-property-not-all pos (point-max) 'agent-monitor-since nil))
        (let* ((end (or (next-single-property-change pos 'agent-monitor-since)
                        (point-max)))
               (new (agent-monitor-dashboard--status-label
                     (get-text-property pos 'agent-monitor-status)
                     (get-text-property pos 'agent-monitor-since)
                     (get-text-property pos 'agent-monitor-progress))))
          (if (string= new (buffer-substring-no-properties pos end))
              (setq pos end)
            (let ((props (text-properties-at pos)))
              (goto-char pos)
              (delete-region pos end)
              (insert (apply #'propertize new props))
              (setq pos (point)))))))))

(defun agent-monitor-dashboard--sort-sessions (sessions)
  "Return SESSIONS ordered ASKING, unread, DONE, IDLE, BUSY, then the rest.
Sessions with the same status keep their relative order."
  (let ((indexed (let ((i -1))
                   (mapcar (lambda (s) (cons (cl-incf i) s)) sessions)))
        (priority (lambda (s)
                    (agent-monitor-dashboard--status-sort-priority
                     (agent-monitor-session-status s)
                     (agent-monitor-dashboard--unread-p s)))))
    (mapcar #'cdr
            (sort indexed
                  (lambda (a b)
                    (let ((pa (funcall priority (cdr a)))
                          (pb (funcall priority (cdr b))))
                      (if (= pa pb)
                          (< (car a) (car b))
                        (< pa pb))))))))

(defvar agent-monitor-dashboard--reply-session)

(defun agent-monitor-dashboard--session-at-point ()
  "Return the session at point, or nil.
In the reply or the detail buffer, that is the session shown."
  (or (get-text-property (point) 'agent-monitor-session)
      (let ((shown (or (bound-and-true-p agent-monitor-dashboard--reply-session)
                       (bound-and-true-p agent-monitor-dashboard--detail-session))))
        (and shown (agent-monitor-dashboard--latest-session shown)))))

(defun agent-monitor-dashboard--wrap-text (text width)
  "Wrap TEXT to WIDTH columns, return as a single string with newlines."
  (if (or (null text) (string-empty-p text))
      ""
    (with-temp-buffer
      (insert text)
      (let ((fill-column width))
        (fill-region (point-min) (point-max)))
      (buffer-string))))

(defun agent-monitor-dashboard--stale-p (session)
  "Return non-nil if SESSION has been IDLE for too long.
The limit is `agent-monitor-dashboard-stale-after'.  A session with no
known start of the state is never stale."
  (let ((since (agent-monitor-session-state-since session)))
    (and agent-monitor-dashboard-stale-after
         since
         (equal (agent-monitor-session-status session) "idle")
         (> (- (float-time) since) agent-monitor-dashboard-stale-after))))

(defun agent-monitor-dashboard--reply-lines (text)
  "Return the display lines of reply TEXT without Markdown scaffolding."
  (let (lines)
    (dolist (line (split-string (or text "") "[\n\r]+"))
      (let ((clean (string-trim
                    (replace-regexp-in-string "\\`[ \t]*#+[ \t]+" "" line))))
        (unless (or (string-empty-p clean)
                    (string-match-p "\\`\\(?:```\\|~~~\\)" clean))
          (push clean lines))))
    (nreverse lines)))

(defun agent-monitor-dashboard--insert-field (label lines width max-lines)
  "Insert LABEL and LINES wrapped to WIDTH, at most MAX-LINES screen lines.
LINES is a string or a list of strings.  Cut text ends with an ellipsis.
Only as much text as MAX-LINES can show is wrapped, so a long reply
costs no more than a short one."
  (let* ((indent (make-string (length label) ?\s))
         (text-width (max 1 (- width (length label) 2)))
         ;; Each wrapped line holds at most TEXT-WIDTH columns and the
         ;; space dropped at its end, so this many characters fill more
         ;; than MAX-LINES + 1 lines, and the lines shown are as if the
         ;; text were not cut (unless a word is wider than a line).
         (limit (* (+ max-lines 2) (1+ text-width)))
         (source (seq-take (if (listp lines)
                               lines
                             (list (replace-regexp-in-string "[\n\r]+" " " lines)))
                           (1+ max-lines)))
         (cut nil)
         (wrapped (cl-mapcan
                   (lambda (line)
                     (when (> (length line) limit)
                       (setq line (substring line 0 limit)
                             cut t))
                     (split-string (agent-monitor-dashboard--wrap-text line text-width)
                                   "\n" t))
                   source))
         (shown (seq-take wrapped max-lines)))
    (when (and shown (or cut (> (length wrapped) max-lines)))
      ;; Make room for the ellipsis, so the line stays as narrow.
      (setcar (last shown)
              (concat (truncate-string-to-width
                       (car (last shown))
                       (max 1 (- text-width (string-width " …"))))
                      " …")))
    (insert (propertize label 'face 'agent-monitor-label) (or (car shown) "") "\n")
    (dolist (line (cdr shown))
      (insert indent line "\n"))))

(defun agent-monitor-dashboard--tokens-string (n)
  "Return token count N in short form: 950, 41.7K, 200K, 1M."
  (let ((short (lambda (x unit)
                 (concat (replace-regexp-in-string
                          "\\.0\\'" "" (format "%.1f" x))
                         unit))))
    (cond ((>= n 1000000) (funcall short (/ n 1000000.0) "M"))
          ((>= n 1000) (funcall short (/ n 1000.0) "K"))
          (t (number-to-string n)))))

(defun agent-monitor-dashboard--context-face (n)
  "Return the face for a context of N tokens."
  (cond ((>= n 600000) 'agent-monitor-context-critical)
        ((>= n 400000) 'agent-monitor-context-very-high)
        ((>= n 300000) 'agent-monitor-context-high)
        ((>= n 200000) 'agent-monitor-context-mid)
        (t 'agent-monitor-context-low)))

(defun agent-monitor-dashboard--fit-path (path columns)
  "Return PATH cut at its start to COLUMNS, keeping its end (the project)."
  (if (<= (string-width path) columns)
      path
    ;; "…" takes 2 columns where ambiguous-width characters are wide
    ;; (e.g. the Japanese language environment).
    (let ((ellipsis "…"))
      (concat ellipsis
              (reverse (truncate-string-to-width
                        (reverse path)
                        (max 0 (- columns (string-width ellipsis)))))))))

(defun agent-monitor-dashboard--type-icon (type)
  "Return the icon of session TYPE, or nil when there is none to show.
An icon with a character Emacs has no font for is not shown.  The icon
has the face `agent-monitor-icon-TYPE', if there is one."
  (let ((icon (cdr (assoc type agent-monitor-dashboard-type-icons)))
        (face (intern-soft (concat "agent-monitor-icon-" type))))
    (and (stringp icon)
         (not (string-empty-p icon))
         (cl-every #'char-displayable-p icon)
         (if (facep face) (propertize icon 'face face) icon))))

(defun agent-monitor-dashboard--insert-model (model context &optional columns)
  "Insert the line with MODEL and CONTEXT (tokens), if either is known.
With COLUMNS, the line is cut to that many columns."
  (let* ((parts (delq nil
                      (list (unless (string-empty-p model)
                              (concat (propertize "Model: " 'face 'agent-monitor-label)
                                      model))
                            (when context
                              (concat (propertize "Context: " 'face 'agent-monitor-label)
                                      (propertize
                                       (agent-monitor-dashboard--tokens-string
                                        context)
                                       'face (agent-monitor-dashboard--context-face
                                              context))))))))
    (when parts
      (let ((line (mapconcat #'identity parts "  ")))
        (insert (if columns
                    (truncate-string-to-width line (max 1 columns) nil nil "…")
                  line)
                "\n")))))

(defun agent-monitor-dashboard--render-session (session width)
  "Render SESSION as a card into the current buffer.
WIDTH is the available window width.  Every card shows the same
fields; with `agent-monitor-dashboard-compact' each takes one line,
cut to fit, and otherwise the prompt, what the agent is doing, and
its reply take a few lines each."
  (let* ((compact agent-monitor-dashboard-compact)
         ;; Like the wrapped fields, cut lines keep 2 columns free, so
         ;; they do not reach the window's edge.
         (columns (max 1 (- width 2)))
         (status (agent-monitor-session-status session))
         (has-buffer (agent-monitor-session-vterm-buffer session))
         (status-face (if has-buffer
                          (agent-monitor-dashboard--status-face status)
                        'agent-monitor-no-buffer))
         (title (or (agent-monitor-session-title session) ""))
         (cwd (abbreviate-file-name (or (agent-monitor-session-cwd session) "")))
         (model (or (agent-monitor-session-model session) ""))
         (context (agent-monitor-session-context session))
         (prompt (or (agent-monitor-session-last-prompt session) ""))
         (activity (agent-monitor-session-activity session))
         (reply (agent-monitor-session-last-reply session))
         (start (point)))
    ;; Line 1: [● ][STATUS PROGRESS% ELAPSED] [icon ]type: title
    (let ((mark (if (agent-monitor-dashboard--unread-p session)
                    (propertize "● " 'face 'agent-monitor-unread)
                  ""))
          (label (agent-monitor-dashboard--label-string
                  status (agent-monitor-session-state-since session) status-face
                  (agent-monitor-session-progress session)
                  (agent-monitor-dashboard--estimated-p session)))
          (type (or (agent-monitor-session-type session) ""))
          (icon (let ((icon (agent-monitor-dashboard--type-icon
                             (agent-monitor-session-type session))))
                  (if icon (concat icon " ") "")))
          (name (if (string-empty-p title)
                    (or (agent-monitor-session-name session) "")
                  title)))
      (insert mark
              label
              " "
              icon
              (propertize type 'face 'agent-monitor-label)
              ": "
              (propertize (if compact
                              (truncate-string-to-width
                               name
                               (max 1 (- columns (string-width mark) (string-width label)
                                         (string-width icon) (string-width type) 3))
                               nil nil "…")
                            name)
                          'face 'agent-monitor-session-name)
              "\n"))
    (insert (propertize "Path: " 'face 'agent-monitor-label)
            (if compact (agent-monitor-dashboard--fit-path cwd (max 1 (- columns 6))) cwd)
            "\n")
    (agent-monitor-dashboard--insert-model model context (and compact columns))
    (agent-monitor-dashboard--insert-field
     "Prompt: " (if (string-empty-p prompt) "(none)" prompt) width (if compact 1 3))
    (when (and activity (not (string-empty-p activity)))
      (agent-monitor-dashboard--insert-field "Now: " activity width (if compact 1 2)))
    ;; While the agent works or asks, the reply on record is from the
    ;; previous turn.  IDLE shows it too: ghostel turns DONE into IDLE
    ;; once the buffer is seen.
    (when (and reply (member status '("done" "idle")))
      (agent-monitor-dashboard--insert-field
       "Reply: " (agent-monitor-dashboard--reply-lines reply) width (if compact 1 3)))
    ;; Subagents reported as OSC 7501 child records
    (dolist (child (agent-monitor-session-children session))
      (let* ((child-status (agent-monitor-data-osc-status (plist-get child :state)))
             (label (or (plist-get child :title) (plist-get child :msg)
                        (plist-get child :id))))
        (insert "  └ "
                (agent-monitor-dashboard--label-string
                 child-status (plist-get child :since)
                 (agent-monitor-dashboard--status-face child-status)
                 (plist-get child :progress))
                " "
                (truncate-string-to-width label (max 1 (- width 20)) nil nil "…")
                "\n")))
    ;; Tint the cards waiting on the user; existing foreground faces win.
    (when (equal status "waiting")
      (add-face-text-property start (point) 'agent-monitor-card-asking t))
    ;; Tag the entire region with the session
    (put-text-property start (point) 'agent-monitor-session session)))

(defun agent-monitor-dashboard--command-keys (commands map)
  "Return the keys of COMMANDS in MAP joined with \"/\", or nil.
COMMANDS is a command or a list of them.  nil when one of them is bound
to no key in MAP (or its parents)."
  (let ((keys (mapcar (lambda (command)
                        (let ((key (where-is-internal command (list map) t)))
                          (and key (key-description key))))
                      (if (listp commands) commands (list commands)))))
    (unless (memq nil keys)
      (mapconcat #'identity keys "/"))))

(defun agent-monitor-dashboard--hint-row-string (row map)
  "Return ROW of a keybinding hint as a string, with keys from MAP.
ROW is a list of (COMMANDS . DESCRIPTION); see
`agent-monitor-dashboard-keybinding-hint'.  nil when no entry of ROW
has keys."
  (let ((items (delq nil
                     (mapcar (lambda (entry)
                               (let ((keys (agent-monitor-dashboard--command-keys
                                            (car entry) map)))
                                 (and keys
                                      (concat (propertize keys 'face 'agent-monitor-help-key)
                                              (propertize (concat ":" (cdr entry))
                                                          'face 'agent-monitor-label)))))
                             row))))
    (and items
         (mapconcat #'identity items (propertize "  " 'face 'agent-monitor-label)))))

(defun agent-monitor-dashboard--insert-keybinding-hint (sep-width rows map)
  "Insert the keybinding hint ROWS, with keys from MAP.
A rule of SEP-WIDTH goes below them.  ROWS is as in
`agent-monitor-dashboard-keybinding-hint'; a row with no keys is
left out."
  (dolist (row rows)
    (let ((line (agent-monitor-dashboard--hint-row-string row map)))
      (when line
        (insert line "\n"))))
  (insert (propertize (make-string sep-width ?─) 'face 'agent-monitor-separator)
          "\n"))

(defun agent-monitor-dashboard--render (sessions)
  "Render all SESSIONS into the current buffer."
  (let* ((inhibit-read-only t)
         (saved-session (agent-monitor-dashboard--session-at-point))
         (saved-line (line-number-at-pos))
         (win (or (get-buffer-window (current-buffer)) (selected-window)))
         (width (window-width win))
         (sep-width (max 1 (min width 80)))
         ;; erase-buffer collapses window-start; keep each window's top line.
         (window-lines (mapcar (lambda (w)
                                 (cons w (line-number-at-pos (window-start w))))
                               (get-buffer-window-list (current-buffer) nil t))))
    (erase-buffer)
    (agent-monitor-dashboard--insert-keybinding-hint
     sep-width agent-monitor-dashboard-keybinding-hint
     agent-monitor-dashboard-mode-map)
    (if (null sessions)
        (insert (propertize "No active AI agent sessions found.\n"
                            'face 'agent-monitor-label))
      (let* ((stale (cl-remove-if-not #'agent-monitor-dashboard--stale-p sessions))
             (shown (if agent-monitor-dashboard--show-stale
                        sessions
                      (cl-remove-if #'agent-monitor-dashboard--stale-p sessions)))
             (first t))
        (dolist (session shown)
          (unless first
            (insert (propertize (make-string sep-width ?─)
                                'face 'agent-monitor-separator)
                    "\n"))
          (setq first nil)
          ;; A single malformed session (e.g. a provider surfacing an
          ;; unexpected value from its data source) must not blank out
          ;; the entire dashboard for every other session.
          (condition-case err
              (agent-monitor-dashboard--render-session session width)
            (error
             (insert (propertize
                      (format "[ERROR] rendering session failed: %s\n"
                              (error-message-string err))
                      'face 'agent-monitor-status-asking)))))
        ;; Sessions quiet for a long time collapse into one line.
        (when stale
          (insert (propertize
                   (format (if agent-monitor-dashboard--show-stale
                               "… %d quiet idle shown (%dm+)  i:hide\n"
                             "… %d quiet idle hidden (%dm+)  i:show\n")
                           (length stale)
                           (/ agent-monitor-dashboard-stale-after 60))
                   'face 'agent-monitor-label)))))
    ;; Restore cursor position
    (goto-char (point-min))
    (if saved-session
        (let ((target-pid (agent-monitor-session-pid saved-session))
              found)
          (while (and (not found) (not (eobp)))
            (let ((s (get-text-property (point) 'agent-monitor-session)))
              (if (and s (equal (agent-monitor-session-pid s) target-pid))
                  (setq found t)
                (forward-line 1)))))
      (forward-line (1- (min saved-line (line-number-at-pos (point-max))))))
    (dolist (cell window-lines)
      (set-window-start (car cell)
                        (save-excursion
                          (goto-char (point-min))
                          (forward-line (1- (cdr cell)))
                          (point))
                        t))))

(defun agent-monitor-dashboard--update-header (sessions)
  "Update the header line based on SESSIONS."
  (let ((count-busy (cl-count-if
                     (lambda (s) (equal (agent-monitor-session-status s) "busy"))
                     sessions))
        (count-idle (cl-count-if
                     (lambda (s) (equal (agent-monitor-session-status s) "idle"))
                     sessions))
        (count-asking (cl-count-if
                       (lambda (s) (equal (agent-monitor-session-status s) "waiting"))
                       sessions))
        (count-done (cl-count-if
                     (lambda (s) (equal (agent-monitor-session-status s) "done"))
                     sessions))
        (count-total (length sessions))
        ;; A count that is not zero has the color of its cards.
        (count-text (lambda (n name face)
                      (let ((text (format "%d %s" n name)))
                        (if (> n 0) (propertize text 'face face) text)))))
    (setq header-line-format
          (let* ((counts (concat
                          (format " AI Sessions: %d total | " count-total)
                          (funcall count-text count-busy "busy" 'agent-monitor-status-busy)
                          " | "
                          (funcall count-text count-idle "idle" 'agent-monitor-status-idle)
                          " | "
                          (funcall count-text count-done "done" 'agent-monitor-status-done)))
                 (base (if (> count-asking 0)
                           (format "%s | %s" counts
                                   (propertize (format "%d ASKING" count-asking)
                                               'face 'agent-monitor-status-asking))
                         counts)))
            (format "%s  [%ds]" base agent-monitor-refresh-interval)))))

(defun agent-monitor-dashboard--refresh ()
  "Refresh dashboard data asynchronously."
  (let ((dashboard-buf (current-buffer)))
    (agent-monitor-data--collect-async
     (lambda (sessions)
       (when (buffer-live-p dashboard-buf)
         (with-current-buffer dashboard-buf
           (setq agent-monitor-dashboard--sessions
                 (agent-monitor-dashboard--sort-sessions sessions))
           (agent-monitor-dashboard--render agent-monitor-dashboard--sessions)
           (agent-monitor-dashboard--update-header agent-monitor-dashboard--sessions)))))))

(defun agent-monitor-dashboard--relayout ()
  "Re-render the last collected sessions without re-collecting data.
Used to keep the layout (e.g. separator width) in sync with the
current window width when it changes."
  (agent-monitor-dashboard--render agent-monitor-dashboard--sessions)
  (agent-monitor-dashboard--update-header agent-monitor-dashboard--sessions))

(defun agent-monitor-dashboard--refresh-if-alive ()
  "Refresh dashboard if the buffer still exists."
  (let ((buf (get-buffer "*agent-monitor*")))
    (if (and buf (buffer-live-p buf))
        (with-current-buffer buf
          (agent-monitor-dashboard--refresh))
      (agent-monitor-dashboard--stop-timer))))

;;; --- OSC 7501 driven redraw ---

(defun agent-monitor-dashboard--on-osc-change (buffer)
  "Schedule one redraw for a reported status change in terminal BUFFER.
Also run when BUFFER's unread mark changes."
  (when (get-buffer "*agent-monitor*")
    (unless (cl-some (lambda (s) (eq (agent-monitor-session-vterm-buffer s) buffer))
                     agent-monitor-dashboard--sessions)
      (setq agent-monitor-dashboard--osc-unknown-buffer t))
    (unless (timerp agent-monitor-dashboard--osc-timer)
      (setq agent-monitor-dashboard--osc-timer
            (run-with-timer agent-monitor-dashboard-osc-debounce nil
                            #'agent-monitor-dashboard--osc-redraw)))))

(defun agent-monitor-dashboard--osc-redraw ()
  "Reapply OSC 7501 records to the displayed sessions and redraw.
A session whose status changed has its agent data read again at once
and a few seconds later, so a prompt just sent, a title written after
it, or a reply written after DONE shows without waiting for the next
collection.  A change in a buffer that no session owns yet means a new
agent, so run a full collection to discover it."
  (setq agent-monitor-dashboard--osc-timer nil)
  (let ((buf (get-buffer "*agent-monitor*"))
        (unknown agent-monitor-dashboard--osc-unknown-buffer))
    (setq agent-monitor-dashboard--osc-unknown-buffer nil)
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (if unknown
            (agent-monitor-dashboard--refresh)
          (dolist (session agent-monitor-dashboard--sessions)
            (let ((before (agent-monitor-session-status session)))
              (agent-monitor-data-apply-osc session)
              (unless (equal (agent-monitor-session-status session) before)
                (agent-monitor-data-reenrich session)
                (agent-monitor-dashboard--schedule-recheck session))))
          (setq agent-monitor-dashboard--sessions
                (agent-monitor-dashboard--sort-sessions agent-monitor-dashboard--sessions))
          (agent-monitor-dashboard--relayout))))))

(defun agent-monitor-dashboard--tick ()
  "Advance elapsed times while the dashboard is on a visible frame."
  (let ((buf (get-buffer "*agent-monitor*")))
    (if (not (buffer-live-p buf))
        (agent-monitor-dashboard--stop-timer)
      (when (get-buffer-window buf 'visible)
        (with-current-buffer buf
          (agent-monitor-dashboard--update-elapsed))))))

(defconst agent-monitor-dashboard--recheck-delays '(1.5 4)
  "Seconds after a status change at which the session's data is read again.
An agent writes some data a moment after it reports the change: Claude
writes the title after the first prompt, and Codex runs its Stop hooks
before the final reply.")

(defun agent-monitor-dashboard--schedule-recheck (session)
  "Read SESSION's agent data again a few seconds from now."
  (dolist (delay agent-monitor-dashboard--recheck-delays)
    (run-at-time delay nil #'agent-monitor-dashboard--recheck session)))

(defun agent-monitor-dashboard--session-data (session)
  "Return the fields of SESSION that its agent data fills in."
  (list (agent-monitor-session-status session)
        (agent-monitor-session-title session)
        (agent-monitor-session-name session)
        (agent-monitor-session-model session)
        (agent-monitor-session-last-prompt session)
        (agent-monitor-session-last-reply session)
        (agent-monitor-session-context session)
        (agent-monitor-session-activity session)))

(defun agent-monitor-dashboard--recheck (session)
  "Re-read SESSION if the dashboard still shows it; redraw on change."
  (let ((buf (get-buffer "*agent-monitor*")))
    (when (and (buffer-live-p buf)
               (with-current-buffer buf
                 (memq session agent-monitor-dashboard--sessions)))
      (let ((before (agent-monitor-dashboard--session-data session)))
        (agent-monitor-data-reenrich session)
        (unless (equal before (agent-monitor-dashboard--session-data session))
          (with-current-buffer buf
            (setq agent-monitor-dashboard--sessions
                  (agent-monitor-dashboard--sort-sessions agent-monitor-dashboard--sessions))
            (agent-monitor-dashboard--relayout)))))))

(defun agent-monitor-dashboard--activity-tick ()
  "Re-read provider activity of BUSY/ASKING sessions; redraw if it changed.
Codex reports no message over OSC and no state change between tools, so
its hook record is the only way to follow it within a turn."
  (let ((buf (get-buffer "*agent-monitor*")))
    (when (and (buffer-live-p buf) (get-buffer-window buf 'visible))
      (with-current-buffer buf
        (let (changed)
          (dolist (session agent-monitor-dashboard--sessions)
            (when (and (member (agent-monitor-session-status session) '("busy" "waiting"))
                       (agent-monitor-data-has-activity-source-p session))
              (let ((before (agent-monitor-session-activity session)))
                (agent-monitor-data-apply-osc session)
                (unless (equal before (agent-monitor-session-activity session))
                  (setq changed t)))))
          (when changed
            (agent-monitor-dashboard--relayout)))))))

(defun agent-monitor-dashboard--start-timer (interval)
  "Start refresh timer with INTERVAL seconds."
  (agent-monitor-dashboard--stop-timer)
  (setq agent-monitor-dashboard--timer
        (run-with-timer 0 interval #'agent-monitor-dashboard--refresh-if-alive))
  (when agent-monitor-dashboard-activity-interval
    (setq agent-monitor-dashboard--activity-timer
          (run-with-timer agent-monitor-dashboard-activity-interval
                          agent-monitor-dashboard-activity-interval
                          #'agent-monitor-dashboard--activity-tick)))
  (when agent-monitor-dashboard-tick-interval
    (setq agent-monitor-dashboard--tick-timer
          (run-with-timer agent-monitor-dashboard-tick-interval
                          agent-monitor-dashboard-tick-interval
                          #'agent-monitor-dashboard--tick)))
  (add-hook 'agent-monitor-osc-change-functions #'agent-monitor-dashboard--on-osc-change)
  (add-hook 'agent-monitor-notify-change-functions #'agent-monitor-dashboard--on-osc-change))

(defun agent-monitor-dashboard--stop-timer ()
  "Stop the refresh, tick, and pending OSC redraw timers."
  (dolist (sym '(agent-monitor-dashboard--timer
                 agent-monitor-dashboard--activity-timer
                 agent-monitor-dashboard--tick-timer
                 agent-monitor-dashboard--osc-timer))
    (when (timerp (symbol-value sym))
      (cancel-timer (symbol-value sym)))
    (set sym nil))
  (remove-hook 'agent-monitor-osc-change-functions #'agent-monitor-dashboard--on-osc-change)
  (remove-hook 'agent-monitor-notify-change-functions #'agent-monitor-dashboard--on-osc-change))

(defun agent-monitor-goto-buffer ()
  "Switch to the terminal buffer for the session at point."
  (interactive)
  (let* ((session (agent-monitor-dashboard--session-at-point))
         (buf (and session (agent-monitor-session-vterm-buffer session))))
    (if buf
        (switch-to-buffer buf)
      (message "No terminal buffer linked to this session"))))

(defun agent-monitor-dashboard--usable-last-window (buf)
  "Return the window that last showed BUF if `o' may display BUF there.
The window must be live, not the selected (dashboard) window, on a
visible frame, and not dedicated to another buffer."
  (let ((win (agent-monitor-data-last-window buf)))
    (and (window-live-p win)
         (not (eq win (selected-window)))
         (eq (frame-visible-p (window-frame win)) t)
         (or (not (window-dedicated-p win))
             (eq (window-buffer win) buf))
         win)))

(defun agent-monitor-goto-buffer-other-window ()
  "Open the terminal buffer for the session at point in another window.
Use the window that last showed the buffer, as recorded by
`agent-monitor-data--track-windows'.  When that window is gone or unusable,
behave like `switch-to-buffer-other-window'."
  (interactive)
  (let* ((session (agent-monitor-dashboard--session-at-point))
         (buf (and session (agent-monitor-session-vterm-buffer session))))
    (if buf
        (let ((win (agent-monitor-dashboard--usable-last-window buf)))
          (pop-to-buffer buf (if win
                                 `((display-buffer-in-previous-window)
                                   (previous-window . ,win)
                                   (inhibit-same-window . t))
                               t)))
      (message "No terminal buffer linked to this session"))))

(defconst agent-monitor-dashboard--prompt-ready-statuses '("idle" "done")
  "Statuses in which an agent takes a prompt from the dashboard.
In other states typed text could land in a pending question.")

(defun agent-monitor-dashboard--prompt-refusal (session)
  "Return why SESSION cannot take a prompt now, or nil if it can.
Without an OSC 7501 report, the status is guessed from the agent's data
read now (see `agent-monitor-data-current-status')."
  (let ((buf (and session (agent-monitor-session-vterm-buffer session))))
    (cond
     ((not session) "No session at point")
     ((not (buffer-live-p buf)) "No terminal buffer linked to this session")
     (t (let ((status (agent-monitor-data-current-status session t)))
          (unless (member status agent-monitor-dashboard--prompt-ready-statuses)
            (format "Not sent: the agent is %s (only IDLE or DONE takes a prompt)"
                    (agent-monitor-dashboard--status-name
                     status (and (not (agent-monitor-data-reported-p session))
                                 (not (equal status "running")))))))))))

(defvar-local agent-monitor-dashboard--prompt-session nil
  "Session the current prompt buffer sends to.")

(defvar-local agent-monitor-dashboard--prompt-return nil
  "(WINDOW . BUFFER) to quit, killing BUFFER, once the prompt is sent.
Set when the prompt buffer is opened from the reply buffer, which is
killed after sending, going back to the dashboard; nil otherwise.")

(defvar agent-monitor-dashboard-prompt-keybinding-hint
  '((agent-monitor-prompt-send . "Send")
    (agent-monitor-prompt-cancel . "Cancel")
    ((agent-monitor-prompt-history-previous agent-monitor-prompt-history-next
      agent-monitor-prompt-history-search)
     . "History")
    (agent-monitor-show-keys . "Help"))
  "Keybinding hint shown in the header line of the prompt buffer.
A list of (COMMANDS . DESCRIPTION), with keys looked up in
`agent-monitor-prompt-mode-map'; see
`agent-monitor-dashboard-keybinding-hint'.")

(defvar-local agent-monitor-dashboard--prompt-cwd nil
  "(CWD . ABBREVIATED) last shown on the tab line of this prompt buffer.
The tab line is evaluated at every redisplay, and `abbreviate-file-name'
asks the file system whether names are case-insensitive each time, so
the abbreviation is kept until the session's directory changes.")

(defun agent-monitor-dashboard--prompt-abbreviated-cwd (session)
  "Return SESSION's directory, abbreviated, for the prompt buffer's tab line."
  (let ((cwd (or (agent-monitor-session-cwd session) "?")))
    (unless (equal (car agent-monitor-dashboard--prompt-cwd) cwd)
      (setq agent-monitor-dashboard--prompt-cwd
            (cons cwd (abbreviate-file-name cwd))))
    (cdr agent-monitor-dashboard--prompt-cwd)))

(defun agent-monitor-dashboard--prompt-target ()
  "Return the tab line of the current prompt buffer: where it sends to."
  (let* ((session agent-monitor-dashboard--prompt-session)
         (status (agent-monitor-data-current-status session)))
    (format " To %s %s [%s]"
            (agent-monitor-session-type session)
            (agent-monitor-dashboard--prompt-abbreviated-cwd session)
            (agent-monitor-dashboard--status-name
             status (and (not (agent-monitor-data-reported-p session))
                         (not (equal status "running")))))))

(defun agent-monitor-dashboard--prompt-header ()
  "Return the header line of the current prompt buffer: its keys."
  (concat " " (or (agent-monitor-dashboard--hint-row-string
                   agent-monitor-dashboard-prompt-keybinding-hint
                   agent-monitor-prompt-mode-map)
                  "")))

(defun agent-monitor-dashboard--open-prompt (session &optional return)
  "Open the prompt buffer for SESSION below the selected window.
Each session has its own buffer, so a draft survives closing and
reopening it.  RETURN is stored as `agent-monitor-dashboard--prompt-return'."
  (let ((vt (and session (agent-monitor-session-vterm-buffer session))))
    (cond
     ((not session) (message "No session at point"))
     ((not (buffer-live-p vt)) (message "No terminal buffer linked to this session"))
     (t
      (let ((buf (get-buffer-create
                  (format "*agent-monitor-prompt: %s*" (buffer-name vt)))))
        (with-current-buffer buf
          (unless (derived-mode-p 'agent-monitor-prompt-mode)
            (agent-monitor-prompt-mode)
            ;; Added after the mode hooks, so a hook that rebuilds the
            ;; list (as one that merges it with cape) leaves it first.
            (add-hook 'completion-at-point-functions
                      #'agent-monitor-dashboard--prompt-command-capf nil t))
          (setq agent-monitor-dashboard--prompt-session session
                agent-monitor-dashboard--prompt-return return))
        (pop-to-buffer buf '((display-buffer-below-selected)
                             (window-height . 15))))))))

(defun agent-monitor-send-prompt ()
  "Open a buffer to write a prompt for the agent of the session at point.
\\<agent-monitor-prompt-mode-map>\\[agent-monitor-prompt-send] there sends it."
  (interactive)
  (agent-monitor-dashboard--open-prompt
   (agent-monitor-dashboard--session-at-point)))

;;; --- Completing slash commands ---

(defcustom agent-monitor-dashboard-prompt-commands
  '("quit" "clear" "usage" "btw" "rename")
  "Claude Code slash commands completed at the start of a prompt.
Each is a command name without its slash.  In the prompt buffer of a
Claude session, a / that begins the prompt offers them, through
`completion-at-point' (and so in Corfu as soon as / is typed)."
  :type '(repeat string)
  :group 'agent-monitor)

(defun agent-monitor-dashboard--prompt-command-capf ()
  "Complete a slash command that begins the prompt of a Claude session.
A member of `completion-at-point-functions' in the prompt buffer; the
commands are `agent-monitor-dashboard-prompt-commands'.  Not exclusive,
so other completion goes on where no command matches."
  (let ((session agent-monitor-dashboard--prompt-session)
        (chars "[:alnum:]_:-"))
    (when (and session
               (equal (agent-monitor-session-type session) "claude")
               agent-monitor-dashboard-prompt-commands)
      (save-excursion
        (let ((end (save-excursion (skip-chars-forward chars) (point))))
          (skip-chars-backward chars)
          (when (eq (char-before) ?/)
            (let ((beg (1- (point))))
              (goto-char beg)
              (skip-chars-backward " \t\n")
              (when (bobp)
                (list beg end
                      (mapcar (lambda (command) (concat "/" command))
                              agent-monitor-dashboard-prompt-commands)
                      :exclusive 'no
                      ;; Corfu would otherwise wait for more than the /.
                      :company-prefix-length t)))))))))

;;; --- Prompt history ---

(defcustom agent-monitor-dashboard-prompt-history-file
  (expand-file-name "agent-monitor-prompt-history.eld" user-emacs-directory)
  "File that keeps the prompts sent from the prompt buffer, or nil for none.
One history, newest first, is shared by all sessions and kept across
restarts.  \\<agent-monitor-prompt-mode-map>\\[agent-monitor-prompt-history-previous] \
and \\[agent-monitor-prompt-history-next] go through it, and \
\\[agent-monitor-prompt-history-search] picks from it."
  :type '(choice (file :tag "File") (const :tag "Keep none" nil))
  :group 'agent-monitor)

(defcustom agent-monitor-dashboard-prompt-history-length 100
  "Number of prompts kept in `agent-monitor-dashboard-prompt-history-file'."
  :type 'integer
  :group 'agent-monitor)

(defvar-local agent-monitor-dashboard--prompt-history-items nil
  "Saved prompts, newest first, as read when going back began.")

(defvar-local agent-monitor-dashboard--prompt-history-index nil
  "Index in `agent-monitor-dashboard--prompt-history-items' shown, or nil.
nil while the buffer holds the user's own draft.")

(defvar-local agent-monitor-dashboard--prompt-draft nil
  "The draft the buffer held when going back through the history began.")

(defun agent-monitor-dashboard--prompt-history-read (&optional set-aside)
  "Return the saved prompts, newest first.
A file that does not hold a history reads as empty.  With SET-ASIDE
non-nil, for a caller about to write the file, it is renamed first, so
that what it holds is not lost."
  (let ((file agent-monitor-dashboard-prompt-history-file))
    (when (and file (file-readable-p file))
      (condition-case err
          (with-temp-buffer
            (let ((coding-system-for-read 'utf-8-unix))
              (insert-file-contents file))
            (goto-char (point-min))
            ;; Nothing but comments and blanks is an empty history.
            (when (re-search-forward "^[ \t]*[^; \t\n]" nil t)
              (goto-char (match-beginning 0))
              (let ((data (read (current-buffer))))
                (unless (listp data)
                  (error "Not a list of prompts"))
                (cl-remove-if-not #'stringp data))))
        (error
         (message "agent-monitor: cannot read %s: %s" file (error-message-string err))
         (when set-aside
           (let ((bad (concat file (format-time-string ".bad-%Y%m%d%H%M%S"))))
             (rename-file file bad)
             (message "agent-monitor: kept the unreadable prompt history as %s" bad)))
         nil)))))

(defun agent-monitor-dashboard--prompt-history-add (text)
  "Save TEXT as the newest prompt, dropping its older copies.
The file is read again first, so prompts another Emacs saved stay.
TEXT is saved without its text properties: text copied from a Markdown
buffer has some that hold a buffer, which cannot be read back."
  (let ((file agent-monitor-dashboard-prompt-history-file)
        (text (substring-no-properties text)))
    (when file
      (let ((coding-system-for-write 'utf-8-unix)
            (print-length nil)
            (print-level nil))
        (condition-case err
            (let ((history (cons text (delete text (agent-monitor-dashboard--prompt-history-read t))))
                  (max (max 1 agent-monitor-dashboard-prompt-history-length)))
              (when (> (length history) max)
                (setq history (cl-subseq history 0 max)))
              (make-directory (file-name-directory (expand-file-name file)) t)
              (with-file-modes #o600
                (with-temp-file file
                  (insert ";; agent-monitor prompt history, newest first"
                          "  -*- coding: utf-8-unix -*-\n")
                  (prin1 history (current-buffer))
                  (insert "\n"))))
          (error
           (message "agent-monitor: cannot save the prompt to %s: %s"
                    file (error-message-string err))))))))

(defun agent-monitor-dashboard--prompt-replace (text)
  "Replace the prompt buffer's text with TEXT, point at its end."
  (erase-buffer)
  (insert text))

(defun agent-monitor-prompt-history-previous ()
  "Replace the prompt with the saved prompt before the one shown.
The first time, that is the newest one, and the draft is kept for
\\<agent-monitor-prompt-mode-map>\\[agent-monitor-prompt-history-next] to bring back."
  (interactive)
  (unless agent-monitor-dashboard--prompt-history-index
    (setq agent-monitor-dashboard--prompt-history-items
          (agent-monitor-dashboard--prompt-history-read)
          agent-monitor-dashboard--prompt-draft (buffer-string)))
  (let ((items agent-monitor-dashboard--prompt-history-items)
        (next (if agent-monitor-dashboard--prompt-history-index
                  (1+ agent-monitor-dashboard--prompt-history-index)
                0)))
    (if (>= next (length items))
        (message (if items "No older prompt" "No saved prompt"))
      (setq agent-monitor-dashboard--prompt-history-index next)
      (agent-monitor-dashboard--prompt-replace (nth next items)))))

(defun agent-monitor-prompt-history-next ()
  "Replace the prompt with the saved prompt after the one shown.
Past the newest one, the draft comes back."
  (interactive)
  (let ((index agent-monitor-dashboard--prompt-history-index))
    (cond
     ((null index) (message "No newer prompt"))
     ((= index 0)
      (setq agent-monitor-dashboard--prompt-history-index nil)
      (agent-monitor-dashboard--prompt-replace (or agent-monitor-dashboard--prompt-draft "")))
     (t
      (setq agent-monitor-dashboard--prompt-history-index (1- index))
      (agent-monitor-dashboard--prompt-replace
       (nth (1- index) agent-monitor-dashboard--prompt-history-items))))))

(defun agent-monitor-prompt-history-search ()
  "Pick a saved prompt with completion and replace the prompt with it.
The saved prompts are offered newest first.  The draft is kept as by
\\<agent-monitor-prompt-mode-map>\\[agent-monitor-prompt-history-previous], \
so \\[agent-monitor-prompt-history-next] goes on from the prompt picked, \
and past the newest one
brings the draft back."
  (interactive)
  (let ((items (agent-monitor-dashboard--prompt-history-read)))
    (if (null items)
        (message "No saved prompt")
      (let* (;; Completion UIs such as vertico sort the candidates unless
             ;; the table says not to; the history is newest first.
             (table (lambda (string pred action)
                      (if (eq action 'metadata)
                          '(metadata (display-sort-function . identity)
                                     (cycle-sort-function . identity))
                        (complete-with-action action items string pred))))
             ;; HIST t: the prompts stay out of `minibuffer-history'.
             (text (completing-read "Saved prompt: " table nil t nil t))
             (index (cl-position text items :test #'string=)))
        (when index
          (unless agent-monitor-dashboard--prompt-history-index
            (setq agent-monitor-dashboard--prompt-draft (buffer-string)))
          (setq agent-monitor-dashboard--prompt-history-items items
                agent-monitor-dashboard--prompt-history-index index)
          (agent-monitor-dashboard--prompt-replace text))))))

;;; --- Checking what was sent ---

(defconst agent-monitor-dashboard--submit-timeout 5
  "Seconds within which an agent sent a prompt should start working.")

(defun agent-monitor-dashboard--watch-submit (buffer)
  "Say so if the agent in BUFFER does not start working soon.
Its state must change to anything but idle: ghostel may acknowledge
DONE as IDLE on the paste itself.  Needs `agent-monitor-osc-mode',
which runs the watchers."
  (when agent-monitor-osc-mode
    (agent-monitor-notify-watch
     buffer agent-monitor-dashboard--submit-timeout
     (lambda (state) (and state (not (equal state "idle"))))
     (lambda (state)
       (when (eq state 'timeout)
         (message "%s did not start working within %ds; the prompt may not have been submitted"
                  (buffer-name buffer) agent-monitor-dashboard--submit-timeout))))))

(defconst agent-monitor-dashboard--interrupt-timeout 3
  "Seconds within which an interrupted agent should stop.")

(defun agent-monitor-interrupt ()
  "Press Esc in the terminal of the session at point to stop its agent.
Only a BUSY or ASKING agent is sent Esc; for an ASKING one, Esc
declines what it asks.  Without an OSC 7501 report, a Claude whose
transcript says it is working counts as BUSY.  C-c is never sent:
twice at an idle prompt, it quits Claude Code."
  (interactive)
  (let* ((session (agent-monitor-dashboard--session-at-point))
         (buf (and session (agent-monitor-session-vterm-buffer session))))
    (cond
     ((not session) (message "No session at point"))
     ((not (buffer-live-p buf)) (message "No terminal buffer linked to this session"))
     (t
      (let ((status (agent-monitor-data-current-status session t))
            (reported (agent-monitor-data-reported-p session)))
        (if (not (member status '("busy" "waiting")))
            (message "Not interrupted: the agent is %s (only BUSY or ASKING)"
                     (agent-monitor-dashboard--status-name
                      status (and (not reported) (not (equal status "running")))))
          (agent-monitor-data-send-escape buf)
          (message "Sent Esc to %s" (buffer-name buf))
          (unless reported
            (agent-monitor-dashboard--schedule-recheck session))
          ;; Only a report shows the agent stopping.
          (when (and agent-monitor-osc-mode reported)
            (agent-monitor-notify-watch
             buf agent-monitor-dashboard--interrupt-timeout
             (lambda (state) (not (member state '("working" "blocked"))))
             (lambda (state)
               (if (eq state 'timeout)
                   (message "%s did not stop within %ds"
                            (buffer-name buf) agent-monitor-dashboard--interrupt-timeout)
                 (message "%s stopped: %s" (buffer-name buf)
                          (agent-monitor-dashboard--status-text
                           (agent-monitor-data-osc-status state)))))))))))))

(defun agent-monitor-prompt-send ()
  "Send the prompt buffer's text to its agent, then close the buffer.
Only an agent that last reported IDLE or DONE over OSC 7501 takes it,
or, without a report, a Claude whose transcript, read now, says its
turn ended; otherwise nothing is sent and the text stays.  The text is pasted
\(bracketed paste), so its newlines stay in the prompt, then Enter is
sent.  The text sent is saved in `agent-monitor-dashboard-prompt-history-file'."
  (interactive)
  (let* ((session (agent-monitor-dashboard--latest-session
                   agent-monitor-dashboard--prompt-session))
         (text (string-trim (buffer-string)))
         (refusal (agent-monitor-dashboard--prompt-refusal session)))
    (cond
     ((string-empty-p text) (message "Nothing to send"))
     (refusal (message "%s" refusal))
     (t
      (let ((vt (agent-monitor-session-vterm-buffer session))
            (return agent-monitor-dashboard--prompt-return)
            (reported (agent-monitor-data-reported-p session)))
        (agent-monitor-data-send vt text t)
        (agent-monitor-dashboard--prompt-history-add text)
        (cond
         ;; Without a report, the transcript shows the prompt taken.
         ((not reported) (agent-monitor-dashboard--schedule-recheck session))
         ;; A slash command such as /clear starts no work to watch for.
         ((not (string-prefix-p "/" text))
          (agent-monitor-dashboard--watch-submit vt)))
        (quit-window t)
        (when (and return
                   (window-live-p (car return))
                   (eq (window-buffer (car return)) (cdr return)))
          (quit-window t (car return)))
        (message "Sent to %s" (buffer-name vt)))))))

(defun agent-monitor-prompt-cancel ()
  "Close the prompt buffer without sending, dropping its text."
  (interactive)
  (quit-window t))

(defvar agent-monitor-prompt-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'agent-monitor-prompt-send)
    (define-key map (kbd "C-c C-k") #'agent-monitor-prompt-cancel)
    (define-key map (kbd "M-p") #'agent-monitor-prompt-history-previous)
    (define-key map (kbd "M-n") #'agent-monitor-prompt-history-next)
    (define-key map (kbd "M-r") #'agent-monitor-prompt-history-search)
    (define-key map (kbd "C-c ?") #'agent-monitor-show-keys)
    map)
  "Keymap for `agent-monitor-prompt-mode'.")

(define-derived-mode agent-monitor-prompt-mode text-mode "AgentMon-Prompt"
  "Major mode for writing a prompt to an agent.
The tab line shows where the prompt goes, and the header line its keys.
\\{agent-monitor-prompt-mode-map}"
  (setq tab-line-format '(:eval (agent-monitor-dashboard--prompt-target))
        header-line-format '(:eval (agent-monitor-dashboard--prompt-header)))
  ;; The tab line here is a second header line, not a row of tabs.
  (face-remap-add-relative 'tab-line 'header-line))

;;; --- Fitting Markdown tables to the window ---

(defconst agent-monitor-dashboard--table-line-re "\\`[ \t]*|"
  "Matches a line of a Markdown table.")

(defconst agent-monitor-dashboard--table-delimiter-re
  "\\`[ \t]*|\\(?:[ \t]*:?-+:?[ \t]*|\\)*[ \t]*:?-+:?[ \t]*|?[ \t]*\\'"
  "Matches the delimiter row under the header of a Markdown table.")

(defconst agent-monitor-dashboard--fence-re "\\`[ \t]*\\(?:```\\|~~~\\)"
  "Matches the line that opens or closes a fenced code block.")

(defconst agent-monitor-dashboard--table-min-width 4
  "Narrowest a column gets when a table is fitted to the window.")

(defun agent-monitor-dashboard--table-cells (line)
  "Return the trimmed cells of the Markdown table LINE.
A bar escaped as \\| does not separate cells."
  (let* ((s (string-trim line))
         (s (if (string-prefix-p "|" s) (substring s 1) s))
         (s (if (and (string-suffix-p "|" s) (not (string-suffix-p "\\|" s)))
                (substring s 0 -1)
              s))
         (start 0)
         cells)
    (dotimes (i (length s))
      (when (and (eq (aref s i) ?|)
                 (not (and (> i 0) (eq (aref s (1- i)) ?\\))))
        (push (string-trim (substring s start i)) cells)
        (setq start (1+ i))))
    (push (string-trim (substring s start)) cells)
    (nreverse cells)))

(defun agent-monitor-dashboard--strip-inline-markup (text)
  "Return TEXT without bold, strike, and code markup, links as their text.
Fitted cells are wrapped, and a wrap inside such markup would break it."
  (replace-regexp-in-string
   "\\*\\*\\|~~\\|`" ""
   (replace-regexp-in-string "\\[\\([^]\n]*\\)\\]([^)\n]*)" "\\1" text)))

(defun agent-monitor-dashboard--wrap-cell (text width)
  "Return TEXT as a list of lines no wider than WIDTH columns.
Text is filled first; a line still too wide (a long word, or a line end
that line breaking rules keep together) is cut by width."
  (let ((filled (with-temp-buffer
                  (insert text)
                  (let ((fill-column width)
                        (adaptive-fill-mode nil))
                    (fill-region (point-min) (point-max)))
                  (buffer-string)))
        lines)
    (dolist (line (split-string filled "\n" t))
      (while (> (string-width line) width)
        (let ((head (truncate-string-to-width line width)))
          (when (string-empty-p head)
            (setq head (substring line 0 1)))
          (push head lines)
          (setq line (substring line (length head)))))
      (push line lines))
    (or (nreverse lines) (list ""))))

(defun agent-monitor-dashboard--table-column-widths (natural available)
  "Share AVAILABLE columns among columns whose widths are NATURAL.
A column no wider than an even share keeps its width.  The others
split what is left: half evenly, so a short label column stays
readable, and half in proportion to their widths.  No column gets
narrower than `agent-monitor-dashboard--table-min-width'."
  (let* ((widths (make-vector (length natural) nil))
         (open (number-sequence 0 (1- (length natural))))
         (left available)
         fits)
    (while (and open
                (setq fits (let ((share (/ left (length open))))
                             (cl-remove-if-not
                              (lambda (i) (<= (nth i natural) share)) open))))
      (dolist (i fits)
        (aset widths i (nth i natural))
        (setq left (- left (nth i natural))))
      (setq open (cl-set-difference open fits)))
    (when open
      (let* ((open (sort open #'<))
             (total (apply #'+ (mapcar (lambda (i) (nth i natural)) open)))
             (even (/ left (* 2 (length open))))
             (rest (- left (* even (length open))))
             (given 0))
        (dolist (i open)
          (let ((w (+ even (/ (* rest (nth i natural)) total))))
            (aset widths i w)
            (setq given (+ given w))))
        ;; Hand the columns lost to rounding to the widest columns.
        (dolist (i (seq-take (sort (copy-sequence open)
                                   (lambda (a b) (> (nth a natural) (nth b natural))))
                             (- left given)))
          (aset widths i (1+ (aref widths i))))
        (dolist (i open)
          (aset widths i (max agent-monitor-dashboard--table-min-width
                              (aref widths i))))
        ;; Take what the minimum added back from the widest columns.
        (let ((excess (- (apply #'+ (mapcar (lambda (i) (aref widths i)) open)) left)))
          (while (> excess 0)
            (let ((widest (car (sort (copy-sequence open)
                                     (lambda (a b) (> (aref widths a) (aref widths b)))))))
              (if (<= (aref widths widest) agent-monitor-dashboard--table-min-width)
                  (setq excess 0)
                (aset widths widest (1- (aref widths widest)))
                (setq excess (1- excess))))))))
    (append widths nil)))

(defun agent-monitor-dashboard--table-row (cells widths)
  "Return the table line of CELLS padded to WIDTHS."
  (concat "|"
          (mapconcat (lambda (cw)
                       (concat " " (car cw)
                               (make-string (max 0 (- (cdr cw) (string-width (car cw))))
                                            ?\s)
                               " |"))
                     (cl-mapcar #'cons cells widths)
                     "")))

(defun agent-monitor-dashboard--table-rule (widths &optional delimiter-cells)
  "Return a delimiter row for columns of WIDTHS.
Alignment colons are copied from DELIMITER-CELLS, the cells of the
table's original delimiter row."
  (concat "|"
          (mapconcat
           (lambda (i)
             (let ((cell (or (nth i delimiter-cells) ""))
                   (w (nth i widths)))
               (concat (if (string-prefix-p ":" cell) ":" "-")
                       (make-string w ?-)
                       (if (string-suffix-p ":" cell) ":" "-")
                       "|")))
           (number-sequence 0 (1- (length widths)))
           "")))

(defun agent-monitor-dashboard--table-row-lines (cells widths)
  "Return the table lines of one row of CELLS, each wrapped to WIDTHS."
  (let* ((wrapped (cl-mapcar #'agent-monitor-dashboard--wrap-cell cells widths))
         (height (apply #'max 1 (mapcar #'length wrapped)))
         lines)
    (dotimes (k height)
      (push (agent-monitor-dashboard--table-row
             (mapcar (lambda (cell-lines) (or (nth k cell-lines) "")) wrapped)
             widths)
            lines))
    (nreverse lines)))

(defun agent-monitor-dashboard--fit-table (header delimiter rows width)
  "Return the lines of the table HEADER, DELIMITER, ROWS fitted to WIDTH.
A table that fits has its cells padded, markup included, so its bars
line up: an agent often writes them unpadded.  `gfm-view-mode' shows
each bar at its column in the text, hidden markup or not.  A table
that does not fit has its cells wrapped, without inline markup, to
share WIDTH, and a rule separates the rows."
  (let* ((head (agent-monitor-dashboard--table-cells header))
         (n (length head))
         (body (mapcar (lambda (row)
                         (let ((cells (agent-monitor-dashboard--table-cells row)))
                           (append (seq-take cells n)
                                   (make-list (max 0 (- n (length cells))) ""))))
                       rows))
         (column-widths (lambda (table)
                          (apply #'cl-mapcar
                                 (lambda (&rest column)
                                   (apply #'max (mapcar #'string-width column)))
                                 table)))
         (written (funcall column-widths (cons head body)))
         (table (mapcar (lambda (row)
                          (mapcar #'agent-monitor-dashboard--strip-inline-markup row))
                        (cons head body)))
         (natural (funcall column-widths table)))
    (if (<= (+ 1 (apply #'+ (mapcar (lambda (w) (+ w 3)) written))) width)
        (cons (agent-monitor-dashboard--table-row head written)
              (cons (agent-monitor-dashboard--table-rule
                     written (agent-monitor-dashboard--table-cells delimiter))
                    (mapcar (lambda (row)
                              (agent-monitor-dashboard--table-row row written))
                            body)))
      (let ((widths (agent-monitor-dashboard--table-column-widths
                     natural (- width 1 (* 3 n))))
            (first t)
            lines)
        (dolist (line (agent-monitor-dashboard--table-row-lines (car table) widths))
          (push line lines))
        (push (agent-monitor-dashboard--table-rule
               widths (agent-monitor-dashboard--table-cells delimiter))
              lines)
        (dolist (row (cdr table))
          (unless first
            (push (agent-monitor-dashboard--table-rule widths) lines))
          (setq first nil)
          (dolist (line (agent-monitor-dashboard--table-row-lines row widths))
            (push line lines)))
        (nreverse lines)))))

(defun agent-monitor-dashboard--fit-tables (text width)
  "Return TEXT with each Markdown table fitted to WIDTH.
See `agent-monitor-dashboard--fit-table'.  Tables inside fenced code
blocks are left alone."
  (let ((lines (split-string text "\n"))
        (fence nil)
        out)
    (while lines
      (let ((line (car lines)))
        (cond
         ((string-match-p agent-monitor-dashboard--fence-re line)
          (setq fence (not fence))
          (push (pop lines) out))
         ((and (not fence)
               (string-match-p agent-monitor-dashboard--table-line-re line)
               (cdr lines)
               (string-match-p agent-monitor-dashboard--table-delimiter-re (cadr lines)))
          (let ((header (pop lines))
                (delimiter (pop lines))
                rows)
            (while (and lines
                        (string-match-p agent-monitor-dashboard--table-line-re (car lines)))
              (push (pop lines) rows))
            (dolist (l (agent-monitor-dashboard--fit-table
                        header delimiter (nreverse rows) width))
              (push l out))))
         (t (push (pop lines) out)))))
    (mapconcat #'identity (nreverse out) "\n")))

;;; --- Reply buffer ---

(defconst agent-monitor-dashboard--reply-buffer-name "*agent-monitor-reply*"
  "Name of the buffer that shows a session's last reply in full.")

(defvar-local agent-monitor-dashboard--reply-session nil
  "Session whose reply the current reply buffer shows.")

(defvar-local agent-monitor-dashboard--detail-session nil
  "Session whose detail the current detail buffer shows.")

(defun agent-monitor-dashboard--latest-session (session)
  "Return the dashboard's current session for SESSION's agent, or SESSION.
A full collection replaces the session objects, so a reply buffer looks
its session up again by terminal buffer and agent type."
  (or (cl-find-if
       (lambda (s)
         (and (eq (agent-monitor-session-vterm-buffer s)
                  (agent-monitor-session-vterm-buffer session))
              (equal (agent-monitor-session-type s)
                     (agent-monitor-session-type session))))
       agent-monitor-dashboard--sessions)
      session))

(defvar agent-monitor-dashboard-reply-keybinding-hint
  '(((agent-monitor-reply-send-prompt . "Send")
     ((agent-monitor-reply-older agent-monitor-reply-newer) . "Older/Newer")
     (agent-monitor-goto-buffer-other-window . "Other Win")
     (agent-monitor-open-dired . "Dired")
     (agent-monitor-open-magit . "Magit"))
    ((agent-monitor-reply-refresh . "Refresh")
     (agent-monitor-interrupt . "Stop")
     (agent-monitor-reply-quit . "Back")
     (agent-monitor-show-keys . "Help")))
  "Rows of the keybinding hint shown at the top of the reply buffer.
Keys are looked up in `agent-monitor-reply-keys-mode-map'; see
`agent-monitor-dashboard-keybinding-hint'.")

(defun agent-monitor-dashboard--keep-faces (start end)
  "Also set each `face' between START and END as `font-lock-face'.
Font lock, as in `gfm-view-mode', clears `face' but keeps `font-lock-face'."
  (let ((pos start))
    (while (< pos end)
      (let ((next (next-single-property-change pos 'face nil end))
            (face (get-text-property pos 'face)))
        (when face
          (put-text-property pos next 'font-lock-face face))
        (setq pos next)))))

(defun agent-monitor-dashboard--insert-reply (session &optional turn index)
  "Insert the key hint, the header, and a full reply of SESSION.
TURN, a (PROMPT . REPLY) from the session's history, is the INDEXth
newest; the newest may be the turn under way, whatever the session's
state.  The header shows when the reply was written, or the prompt
when there is no reply yet.  On the newest page, while the agent works
or asks, what it reports doing or waiting for (`Now:') comes before the
reply.  Without TURN, the session's last prompt and reply are shown.
The reply is inserted as written, tables lined up and fitted to the
window."
  (let* ((status (agent-monitor-session-status session))
         (index (or index 0))
         (prompt (if turn
                     (or (car turn) "(too far back to find)")
                   (agent-monitor-session-last-prompt session)))
         (reply (if turn (cdr turn) (agent-monitor-session-last-reply session)))
         (win (or (get-buffer-window (current-buffer)) (selected-window)))
         (sep-width (max 1 (min (window-width win) 80)))
         (start (point)))
    (agent-monitor-dashboard--insert-keybinding-hint
     sep-width agent-monitor-dashboard-reply-keybinding-hint
     agent-monitor-reply-keys-mode-map)
    (insert (agent-monitor-dashboard--label-string
             status nil (agent-monitor-dashboard--status-face status) nil
             (agent-monitor-dashboard--estimated-p session))
            " "
            (propertize (or (agent-monitor-session-type session) "")
                        'face 'agent-monitor-label)
            " "
            (abbreviate-file-name (or (agent-monitor-session-cwd session) ""))
            (let ((time (and turn (or (agent-monitor-data-text-time (cdr turn))
                                      (agent-monitor-data-text-time (car turn))))))
              (if time
                  (propertize (format-time-string "  %Y-%m-%d %H:%M" time)
                              'face 'agent-monitor-label)
                ""))
            (if (> index 0)
                (propertize (format "  (%d turn%s back)" index (if (= index 1) "" "s"))
                            'face 'agent-monitor-label)
              "")
            "\n")
    (when (and prompt (not (string-empty-p prompt)))
      (insert (propertize "Prompt: " 'face 'agent-monitor-label) prompt "\n"))
    ;; Claude Code writes a message to the transcript only once its tool
    ;; call ends, so the question being asked, or the text before the
    ;; tool running, is not there yet; what the agent reports is.
    (let ((activity (agent-monitor-session-activity session)))
      (when (and (= index 0) (member status '("busy" "waiting"))
                 activity (not (string-empty-p activity)))
        (insert (propertize "Now: " 'face 'agent-monitor-label) activity "\n")))
    ;; Without a history, the reply is the card's, from the last
    ;; finished turn.  IDLE counts as finished: ghostel turns DONE into
    ;; IDLE once the buffer is seen.
    (when (and reply (not (string-empty-p reply)) (null turn))
      (when (member status '("busy" "waiting" "error"))
        (insert (propertize "(From the previous turn; the agent has not finished this one.)"
                            'face 'agent-monitor-label)
                "\n"))
      (when (agent-monitor-data-osc-reply-p session)
        (insert (propertize (format "(Only the first line: %s reports no more of its reply.)"
                                    (agent-monitor-session-type session))
                            'face 'agent-monitor-label)
                "\n")))
    ;; The rule is the key hint's; the blank line after it keeps the
    ;; reply's Markdown starting a block, as in `gfm-view-mode'.
    (insert (propertize (make-string sep-width ?─) 'face 'agent-monitor-separator)
            "\n\n")
    (agent-monitor-dashboard--keep-faces start (point))
    (if (or (null reply) (string-empty-p reply))
        (insert (if turn
                    "(Nothing written in this turn yet.)\n"
                  "(No reply recorded for this session.)\n"))
      (insert (agent-monitor-dashboard--fit-tables
               reply (agent-monitor-dashboard--reply-fit-width win)))
      (unless (bolp) (insert "\n")))))

(defvar-local agent-monitor-dashboard--reply-width nil
  "Width the reply buffer's tables were last fitted to.")

(defconst agent-monitor-dashboard--reply-table-margin 5
  "Columns kept free to the right of a table fitted in the reply buffer.
A row as wide as the window would wrap, and a table can come out wider
than its character widths say (for example, with characters a font
draws wider than `string-width' counts).")

(defun agent-monitor-dashboard--reply-fit-width (window)
  "Return the width tables are fitted to in WINDOW.
`agent-monitor-dashboard--reply-table-margin' columns are kept free."
  (max 1 (- (window-body-width window)
            agent-monitor-dashboard--reply-table-margin)))

(defvar-local agent-monitor-dashboard--reply-history nil
  "Reply history of the reply buffer's session, or nil if it has none.")

(defvar-local agent-monitor-dashboard--reply-index 0
  "Which reply the reply buffer shows: 0 for the newest, 1 before it...")

(defun agent-monitor-dashboard--render-reply (&optional keep-position)
  "Redraw the current reply buffer from the dashboard's latest data.
With KEEP-POSITION, stay on the same line; otherwise go to the top."
  (let ((session (agent-monitor-dashboard--latest-session
                  agent-monitor-dashboard--reply-session))
        (turn (and agent-monitor-dashboard--reply-history
                   (agent-monitor-data-history-turn
                    agent-monitor-dashboard--reply-history
                    agent-monitor-dashboard--reply-index)))
        (line (line-number-at-pos))
        (win (or (get-buffer-window (current-buffer)) (selected-window)))
        (inhibit-read-only t))
    (setq agent-monitor-dashboard--reply-session session
          agent-monitor-dashboard--reply-width
          (agent-monitor-dashboard--reply-fit-width win))
    (erase-buffer)
    (agent-monitor-dashboard--insert-reply
     session turn agent-monitor-dashboard--reply-index)
    (goto-char (point-min))
    (when keep-position
      (forward-line (1- line)))))

(defun agent-monitor-dashboard--reply-refit ()
  "Redraw the reply buffer when its window's width has changed.
Runs from the buffer-local `window-configuration-change-hook', with the
window showing the buffer selected."
  (when (and agent-monitor-dashboard--reply-session
             (not (eql agent-monitor-dashboard--reply-width
                       (agent-monitor-dashboard--reply-fit-width (selected-window)))))
    (agent-monitor-dashboard--render-reply t)))

(defcustom agent-monitor-reply-hook nil
  "Hook run in the reply buffer each time `agent-monitor-show-reply' fills it.
When markdown-mode is available the buffer is in `gfm-view-mode', but
the hooks of `text-mode', `markdown-mode', `gfm-mode', and
`gfm-view-mode' do not run there, so modes meant for Markdown files
\(such as `view-mode') stay out.  Add here what the reply buffer should
have, for example `valign-mode'."
  :type 'hook
  :group 'agent-monitor)

(defun agent-monitor-dashboard--reply-major-mode ()
  "Turn on the reply buffer's major mode.
`gfm-view-mode' when markdown-mode can be loaded, so Markdown shows
with its markup hidden; otherwise `agent-monitor-reply-mode'."
  (if (require 'markdown-mode nil t)
      (let ((text-mode-hook nil)
            ;; Else `read-only-mode' enters `view-mode', whose keys
            ;; (such as `r' to edit) take over the buffer.
            (view-read-only nil)
            (markdown-mode-hook nil)
            (gfm-mode-hook nil)
            (gfm-view-mode-hook nil))
        (gfm-view-mode))
    (agent-monitor-reply-mode)))

(defun agent-monitor-show-reply ()
  "Show the full last reply of the session at point, in the same window.
The buffer's `default-directory' is the session's working directory, so
a relative path in the reply opens from there (as with `ffap').
A DONE session's unread mark goes: the reply is what it finished with.
An ASKING or ERROR session's mark stays, since the reply does not show
what it asks or what failed."
  (interactive)
  (let ((session (agent-monitor-dashboard--session-at-point)))
    (if (not session)
        (message "No session at point")
      (let ((buf (get-buffer-create agent-monitor-dashboard--reply-buffer-name)))
        (with-current-buffer buf
          (agent-monitor-dashboard--reply-major-mode)
          ;; Paths in the reply are relative to where the agent works.
          (let ((dir (agent-monitor-session-cwd session)))
            (when (and dir (file-directory-p dir))
              (setq default-directory (file-name-as-directory dir))))
          (buffer-disable-undo)
          (agent-monitor-reply-keys-mode 1)
          (add-hook 'window-configuration-change-hook
                    #'agent-monitor-dashboard--reply-refit nil t)
          (setq agent-monitor-dashboard--reply-session session)
          (agent-monitor-dashboard--reset-reply-history)
          (agent-monitor-dashboard--render-reply)
          (run-hooks 'agent-monitor-reply-hook))
        (pop-to-buffer-same-window buf)
        (when (equal (agent-monitor-data-current-status session) "done")
          (agent-monitor-notify-mark-read
           (agent-monitor-session-vterm-buffer session)))))))

(defun agent-monitor-dashboard--reset-reply-history ()
  "Start the reply buffer's history over, at the newest reply."
  (setq agent-monitor-dashboard--reply-history
        (agent-monitor-data-history
         (agent-monitor-dashboard--latest-session
          agent-monitor-dashboard--reply-session))
        agent-monitor-dashboard--reply-index 0))

(defun agent-monitor-reply-refresh ()
  "Redraw the reply buffer from the dashboard's latest data.
The transcript is read again, and the newest reply is shown."
  (interactive)
  (agent-monitor-dashboard--reset-reply-history)
  (agent-monitor-dashboard--render-reply))

(defun agent-monitor-reply-older ()
  "Show the reply before the one shown, with its prompt."
  (interactive)
  (let ((history agent-monitor-dashboard--reply-history)
        (index (1+ agent-monitor-dashboard--reply-index)))
    (if (and history (agent-monitor-data-history-turn history index))
        (progn
          (setq agent-monitor-dashboard--reply-index index)
          (agent-monitor-dashboard--render-reply))
      (message (if history "No older reply" "No reply history for this agent")))))

(defun agent-monitor-reply-newer ()
  "Show the reply after the one shown, with its prompt."
  (interactive)
  (if (> agent-monitor-dashboard--reply-index 0)
      (progn
        (setq agent-monitor-dashboard--reply-index
              (1- agent-monitor-dashboard--reply-index))
        (agent-monitor-dashboard--render-reply))
    (message "This is the newest reply")))

(defun agent-monitor-reply-quit ()
  "Kill the reply buffer and go back to what its window showed before."
  (interactive)
  (quit-window t))

(defun agent-monitor-reply-send-prompt ()
  "Open a buffer to write a prompt for the agent whose reply is shown.
Once the prompt is sent, the reply buffer is killed, going back to the
dashboard."
  (interactive)
  (agent-monitor-dashboard--open-prompt
   (agent-monitor-dashboard--latest-session agent-monitor-dashboard--reply-session)
   (cons (selected-window) (current-buffer))))

(defun agent-monitor-reply-next-heading (&optional arg)
  "Move to the next heading of the reply; with ARG, the ARGth one.
Headings are known only when the buffer is in `gfm-view-mode'."
  (interactive "p")
  (if (derived-mode-p 'markdown-mode)
      (markdown-next-visible-heading arg)
    (message "No headings: markdown-mode is not available")))

(defun agent-monitor-reply-previous-heading (&optional arg)
  "Move to the previous heading of the reply; with ARG, the ARGth one.
Headings are known only when the buffer is in `gfm-view-mode'."
  (interactive "p")
  (if (derived-mode-p 'markdown-mode)
      (markdown-previous-visible-heading arg)
    (message "No headings: markdown-mode is not available")))

(defvar agent-monitor-reply-keys-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "s") #'agent-monitor-reply-send-prompt)
    (define-key map (kbd "g") #'agent-monitor-reply-refresh)
    (define-key map (kbd "M-p") #'agent-monitor-reply-older)
    (define-key map (kbd "M-n") #'agent-monitor-reply-newer)
    (define-key map (kbd "o") #'agent-monitor-goto-buffer-other-window)
    (define-key map (kbd "d") #'agent-monitor-open-dired)
    (define-key map (kbd "G") #'agent-monitor-open-magit)
    (define-key map (kbd "x") #'agent-monitor-launch)
    (define-key map (kbd "C-c C-k") #'agent-monitor-interrupt)
    (define-key map (kbd "q") #'agent-monitor-reply-quit)
    (define-key map (kbd "?") #'agent-monitor-show-keys)
    ;; Reading, as in a Markdown file in `view-mode'.
    (define-key map (kbd "n") #'next-line)
    (define-key map (kbd "p") #'previous-line)
    (define-key map (kbd "f") #'forward-char)
    (define-key map (kbd "b") #'backward-char)
    (define-key map (kbd "l") #'recenter-top-bottom)
    (define-key map (kbd "v") #'scroll-up-command)
    (define-key map (kbd "V") #'scroll-down-command)
    (define-key map (kbd "N") #'agent-monitor-reply-next-heading)
    (define-key map (kbd "P") #'agent-monitor-reply-previous-heading)
    map)
  "Keymap for `agent-monitor-reply-keys-mode'.")

(define-minor-mode agent-monitor-reply-keys-mode
  "Keys of the agent-monitor reply buffer.
A minor mode, so the keys win over those of the major mode (such as
`gfm-view-mode').
\\{agent-monitor-reply-keys-mode-map}"
  :lighter nil)

(define-derived-mode agent-monitor-reply-mode special-mode "AgentMon-Reply"
  "Major mode for the reply buffer when markdown-mode is not available.
The reply shows as the agent wrote it, Markdown markup included.")

(defun agent-monitor-open-dired ()
  "Open dired in the working directory of the session at point."
  (interactive)
  (let ((session (agent-monitor-dashboard--session-at-point)))
    (if (not session)
        (message "No session at point")
      (let ((dir (agent-monitor-session-cwd session)))
        (if (and dir (file-directory-p dir))
            (dired dir)
          (message "Directory not found: %s" dir))))))

(defun agent-monitor-open-magit ()
  "Show `magit-status' for the working directory of the session at point.
It runs as if \\[magit-status] were typed in that directory, so a
directory below the top of a repository shows that repository, and a
prefix argument works as in `magit-status'."
  (interactive)
  (let ((session (agent-monitor-dashboard--session-at-point)))
    (if (not session)
        (message "No session at point")
      (let ((dir (agent-monitor-session-cwd session)))
        (cond
         ((not (and dir (file-directory-p dir)))
          (message "Directory not found: %s" dir))
         ((not (require 'magit nil t))
          (message "magit is not installed"))
         (t
          (let ((default-directory (file-name-as-directory dir)))
            (call-interactively #'magit-status))))))))

(defun agent-monitor-show-detail ()
  "Show detailed transcript for the session at point."
  (interactive)
  (let ((session (agent-monitor-dashboard--session-at-point)))
    (if (not session)
        (message "No session at point")
      (let ((buf (get-buffer-create "*agent-monitor-detail*")))
        (with-current-buffer buf
          (agent-monitor-detail-mode)
          (setq agent-monitor-dashboard--detail-session session)
          (agent-monitor-dashboard--render-detail))
        (switch-to-buffer buf)))))

(defvar agent-monitor-dashboard-detail-keybinding-hint
  '(((agent-monitor-send-prompt . "Send")
     (agent-monitor-goto-buffer-other-window . "Other Win")
     (agent-monitor-open-dired . "Dired")
     (agent-monitor-open-magit . "Magit"))
    ((agent-monitor-detail-refresh . "Refresh")
     (agent-monitor-interrupt . "Stop")
     (agent-monitor-detail-quit . "Back")
     (agent-monitor-show-keys . "Help")))
  "Rows of the keybinding hint shown at the top of the detail buffer.
Keys are looked up in `agent-monitor-detail-mode-map'; see
`agent-monitor-dashboard-keybinding-hint'.")

(defun agent-monitor-dashboard--render-detail ()
  "Fill the detail buffer with the latest detail of its session."
  (let ((inhibit-read-only t)
        (session (agent-monitor-dashboard--latest-session
                  agent-monitor-dashboard--detail-session))
        (win (or (get-buffer-window (current-buffer)) (selected-window))))
    (erase-buffer)
    (agent-monitor-dashboard--insert-keybinding-hint
     (max 1 (min (window-width win) 80))
     agent-monitor-dashboard-detail-keybinding-hint
     agent-monitor-detail-mode-map)
    (insert (agent-monitor-data--get-detail session))
    (goto-char (point-min))))

(defun agent-monitor-detail-refresh ()
  "Read the session's detail again."
  (interactive)
  (agent-monitor-dashboard--render-detail))

(defun agent-monitor-detail-quit ()
  "Kill the detail buffer and go back to what its window showed before."
  (interactive)
  (quit-window t))

(defvar agent-monitor-detail-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "s") #'agent-monitor-send-prompt)
    (define-key map (kbd "o") #'agent-monitor-goto-buffer-other-window)
    (define-key map (kbd "d") #'agent-monitor-open-dired)
    (define-key map (kbd "G") #'agent-monitor-open-magit)
    (define-key map (kbd "g") #'agent-monitor-detail-refresh)
    (define-key map (kbd "C-c C-k") #'agent-monitor-interrupt)
    (define-key map (kbd "q") #'agent-monitor-detail-quit)
    (define-key map (kbd "?") #'agent-monitor-show-keys)
    map)
  "Keymap for `agent-monitor-detail-mode'.")

(define-derived-mode agent-monitor-detail-mode special-mode "AgentMon-Detail"
  "Major mode for the detail of a session.
\\{agent-monitor-detail-mode-map}"
  (buffer-disable-undo))

(defun agent-monitor-next-session ()
  "Move point to the next session."
  (interactive)
  (let ((current (agent-monitor-dashboard--session-at-point))
        found)
    (save-excursion
      (while (and (not found) (not (eobp)))
        (forward-line 1)
        (let ((s (get-text-property (point) 'agent-monitor-session)))
          (when (and s (not (eq s current)))
            (setq found (point))))))
    (when found (goto-char found))))

(defun agent-monitor-prev-session ()
  "Move point to the previous session."
  (interactive)
  (let ((current (agent-monitor-dashboard--session-at-point))
        found)
    (save-excursion
      (while (and (not (bobp))
                  (eq (get-text-property (point) 'agent-monitor-session) current))
        (forward-line -1))
      (while (and (not (bobp))
                  (not (get-text-property (point) 'agent-monitor-session)))
        (forward-line -1))
      (let ((prev (get-text-property (point) 'agent-monitor-session)))
        (when prev
          (while (and (not (bobp))
                      (eq (get-text-property (point) 'agent-monitor-session) prev))
            (forward-line -1))
          (unless (eq (get-text-property (point) 'agent-monitor-session) prev)
            (forward-line 1))
          (setq found (point)))))
    (when found (goto-char found))))

(defvar agent-monitor-dashboard-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'agent-monitor-goto-buffer)
    (define-key map (kbd "o") #'agent-monitor-goto-buffer-other-window)
    (define-key map (kbd "d") #'agent-monitor-open-dired)
    (define-key map (kbd "G") #'agent-monitor-open-magit)
    (define-key map (kbd "D") #'agent-monitor-show-detail)
    (define-key map (kbd "g") #'agent-monitor-dashboard-revert)
    (define-key map (kbd "n") #'agent-monitor-next-session)
    (define-key map (kbd "p") #'agent-monitor-prev-session)
    (define-key map (kbd "i") #'agent-monitor-dashboard-toggle-quiet-idle)
    (define-key map (kbd "v") #'agent-monitor-dashboard-toggle-compact)
    (define-key map (kbd "R") #'agent-monitor-resume)
    (define-key map (kbd "x") #'agent-monitor-launch)
    (define-key map (kbd "s") #'agent-monitor-send-prompt)
    (define-key map (kbd "r") #'agent-monitor-show-reply)
    (define-key map (kbd "C-c C-k") #'agent-monitor-interrupt)
    (define-key map (kbd "q") #'quit-window)
    (define-key map (kbd "?") #'agent-monitor-show-keys)
    map)
  "Keymap for `agent-monitor-dashboard-mode'.")

;;; --- Key list ---

(defun agent-monitor-dashboard--keymap-bindings (map &optional prefix)
  "Return the bindings of MAP, not of its parents, as (KEY . COMMAND).
KEY is a key vector under PREFIX; prefix keys are followed, so a key
like C-c C-c is one binding.  They come in the order MAP lists them."
  (let (bindings)
    (cl-labels ((walk (map prefix)
                  (map-keymap-internal
                   (lambda (event def)
                     (unless (memq event '(remap t))
                       (let ((key (vconcat prefix (vector event))))
                         (cond ((keymapp def) (walk def key))
                               ;; A symbol may name a command not loaded yet.
                               ((and def (or (symbolp def) (commandp def)))
                                (push (cons key def) bindings))))))
                   map)))
      (walk map prefix))
    ;; A sparse keymap lists its newest binding first.
    bindings))

(defun agent-monitor-dashboard--key-name (key)
  "Return the name of KEY, with ESC followed by a character as M-."
  (if (and (= (length key) 2) (eq (aref key 0) ?\e) (characterp (aref key 1)))
      (key-description (vector (event-apply-modifier (aref key 1) 'meta 27 "M-")))
    (key-description key)))

(defun agent-monitor-dashboard--buffer-keymap ()
  "Return the agent-monitor keymap of the current buffer, or nil."
  (cond ((bound-and-true-p agent-monitor-reply-keys-mode)
         agent-monitor-reply-keys-mode-map)
        ((derived-mode-p 'agent-monitor-dashboard-mode) agent-monitor-dashboard-mode-map)
        ((derived-mode-p 'agent-monitor-prompt-mode) agent-monitor-prompt-mode-map)
        ((derived-mode-p 'agent-monitor-detail-mode) agent-monitor-detail-mode-map)))

(defun agent-monitor-show-keys ()
  "Show the agent-monitor keys of the current buffer, from its keymap.
A key you bound in that keymap is listed too.  Keys of the major mode
it is based on (such as `gfm-view-mode') are not; \\[describe-mode]
lists every key.  The list's window is selected, so q closes it,
except from the prompt buffer, where `help-window-select' decides."
  (interactive)
  (let ((map (agent-monitor-dashboard--buffer-keymap))
        (name (buffer-name)))
    (if (not map)
        (message "Not an agent-monitor buffer")
      (let* ((rows (mapcar (lambda (binding)
                             (cons (agent-monitor-dashboard--key-name (car binding))
                                   ;; nil for a command not loaded yet, or
                                   ;; a keyboard macro.
                                   (let ((doc (ignore-errors
                                                (documentation (cdr binding)))))
                                     (if doc
                                         (car (split-string doc "\n"))
                                       (format "%s" (cdr binding))))))
                           (agent-monitor-dashboard--keymap-bindings map)))
             (width (apply #'max 0 (mapcar (lambda (row) (string-width (car row))) rows)))
             ;; Select the list, so `q' closes it rather than the buffer
             ;; below; but not while writing a prompt.
             (help-window-select (if (derived-mode-p 'agent-monitor-prompt-mode)
                                     help-window-select
                                   t)))
        (with-help-window "*agent-monitor-keys*"
          (princ (format "Keys of %s:\n\n" name))
          (dolist (row rows)
            (princ (concat (truncate-string-to-width (car row) width nil ?\s)
                           "  " (cdr row) "\n")))
          (princ "\nOther keys of the buffer: C-h m.\n"))))))

(defun agent-monitor-dashboard-toggle-quiet-idle ()
  "Show or hide sessions that have been IDLE for a long time."
  (interactive)
  (setq agent-monitor-dashboard--show-stale (not agent-monitor-dashboard--show-stale))
  (agent-monitor-dashboard--relayout))

(defun agent-monitor-dashboard-toggle-compact ()
  "Switch this dashboard between the compact and the full card view."
  (interactive)
  (setq-local agent-monitor-dashboard-compact (not agent-monitor-dashboard-compact))
  (agent-monitor-dashboard--relayout))

(defun agent-monitor-dashboard-revert ()
  "Manually refresh the dashboard."
  (interactive)
  (agent-monitor-dashboard--refresh))

(define-derived-mode agent-monitor-dashboard-mode special-mode "AgentMon"
  "Major mode for the agent-monitor dashboard."
  ;; The buffer is regenerated, never edited; undo records would only pile up.
  (buffer-disable-undo)
  (setq-local revert-buffer-function
              (lambda (_ignore-auto _noconfirm)
                (agent-monitor-dashboard--refresh)))
  (add-hook 'kill-buffer-hook #'agent-monitor-dashboard--stop-timer nil t)
  (add-hook 'window-configuration-change-hook
            #'agent-monitor-dashboard--relayout nil t))

(provide 'agent-monitor-dashboard)
;;; agent-monitor-dashboard.el ends here
