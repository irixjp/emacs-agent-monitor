;;; agent-monitor-dashboard.el --- Dashboard UI for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Provides a card-style dashboard showing all AI agent sessions.

;;; Code:

(require 'cl-lib)
(require 'agent-monitor-data)

(defvar agent-monitor-refresh-interval)
(declare-function agent-monitor-resume "agent-monitor-resume")
(declare-function vterm-send-string "vterm")
(declare-function vterm-send-return "vterm")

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
  "When non-nil, size each card by its state for small windows.
ASKING, DONE, and ERROR get details, BUSY gets what it is doing, and
other states get one line.  `v' toggles this in the dashboard."
  :type 'boolean
  :group 'agent-monitor)

(defcustom agent-monitor-dashboard-stale-after 1800
  "Seconds of IDLE after which a session collapses into a summary line.
nil keeps every session visible.  `i' toggles showing them."
  :type '(choice (integer :tag "Seconds") (const :tag "Never" nil))
  :group 'agent-monitor)

(defface agent-monitor-card-asking
  '((((background dark)) :background "#3a2f05")
    (t :background "#fff3cc"))
  "Background of cards waiting on the user."
  :group 'agent-monitor)

(defface agent-monitor-card-done
  '((((background dark)) :background "#0f2e1b")
    (t :background "#e4f4e8"))
  "Background of cards that finished a turn."
  :group 'agent-monitor)

(defvar-local agent-monitor-dashboard--show-stale nil
  "Non-nil to show sessions that have been IDLE for a long time.")

(defcustom agent-monitor-dashboard-osc-debounce 0.3
  "Seconds to gather OSC 7501 status changes before one redraw."
  :type 'number
  :group 'agent-monitor)

(defface agent-monitor-no-buffer
  '((t :foreground "gray50"))
  "Face for sessions with no linked vterm buffer."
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

(defface agent-monitor-help-key
  '((t :inherit agent-monitor-label :weight bold))
  "Face for key names in the keybinding hint line."
  :group 'agent-monitor)

(defconst agent-monitor-dashboard--keybinding-hint
  '((("RET" . "Open") ("o" . "Other Win") ("d" . "Dired") ("D" . "Detail"))
    (("g" . "Refresh") ("n/p" . "Next/Prev") ("q" . "Quit"))
    (("i" . "Quiet idle") ("v" . "Compact/Full") ("R" . "Resume"))
    (("s" . "Send")))
  "Rows of (KEY . DESCRIPTION) shown as a hint below the header line.
Each inner list is rendered on its own line, since agent-monitor is meant
to be used in narrow windows.")

(defvar agent-monitor-dashboard--sessions nil
  "Current list of sessions displayed in the dashboard.")

(defvar agent-monitor-dashboard--timer nil
  "Refresh timer for the dashboard.")

(defvar agent-monitor-dashboard--tick-timer nil
  "Timer that redraws elapsed times.")

(defvar agent-monitor-dashboard--osc-timer nil
  "Pending debounced redraw after OSC 7501 changes.")

(defvar agent-monitor-dashboard--osc-unknown-buffer nil
  "Non-nil when a changed vterm buffer belongs to no displayed session.")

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

(defun agent-monitor-dashboard--status-sort-priority (status)
  "Return the display sort priority for STATUS.
Lower values are shown first: ASKING, DONE, IDLE, then BUSY/RUNNING,
with any other status shown last."
  (cond
   ((equal status "waiting") 0)
   ((equal status "done") 1)
   ((equal status "idle") 2)
   ((equal status "busy") 3)
   ((equal status "running") 3)
   (t 4)))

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

(defun agent-monitor-dashboard--status-label (status since &optional progress)
  "Return \"[STATUS PROGRESS% ELAPSED]\" text for STATUS that began at SINCE.
PROGRESS, a percentage, is left out when nil."
  (let ((elapsed (agent-monitor-dashboard--format-elapsed since)))
    (format "[%s%s%s]" (agent-monitor-dashboard--status-text status)
            (if progress (format " %d%%" progress) "")
            (if elapsed (concat " " elapsed) ""))))

(defun agent-monitor-dashboard--label-string (status since face &optional progress)
  "Return the status label for STATUS that began at SINCE, shown in FACE.
PROGRESS is the percentage done, or nil.  A label with an elapsed time
carries SINCE, STATUS, and PROGRESS as text properties so
`agent-monitor-dashboard--update-elapsed' can rewrite it in place."
  (let ((label (propertize (agent-monitor-dashboard--status-label status since progress)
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
  "Return SESSIONS ordered ASKING, DONE, IDLE, BUSY, then everything else.
Sessions with the same status keep their relative order."
  (let ((indexed (let ((i -1))
                   (mapcar (lambda (s) (cons (cl-incf i) s)) sessions))))
    (mapcar #'cdr
            (sort indexed
                  (lambda (a b)
                    (let ((pa (agent-monitor-dashboard--status-sort-priority
                               (agent-monitor-session-status (cdr a))))
                          (pb (agent-monitor-dashboard--status-sort-priority
                               (agent-monitor-session-status (cdr b)))))
                      (if (= pa pb)
                          (< (car a) (car b))
                        (< pa pb))))))))

(defun agent-monitor-dashboard--session-at-point ()
  "Return the session at point, or nil."
  (get-text-property (point) 'agent-monitor-session))

(defun agent-monitor-dashboard--wrap-text (text width)
  "Wrap TEXT to WIDTH columns, return as a single string with newlines."
  (if (or (null text) (string-empty-p text))
      ""
    (with-temp-buffer
      (insert text)
      (let ((fill-column width))
        (fill-region (point-min) (point-max)))
      (buffer-string))))

(defun agent-monitor-dashboard--card-format (session)
  "Return how SESSION's card is drawn: `full', `detail', `busy', or `line'.
In the compact view, cards that need a look (ASKING, DONE, ERROR) get
details, BUSY gets what it is doing, and the rest get a single line."
  (let ((status (agent-monitor-session-status session)))
    (cond
     ((not agent-monitor-dashboard-compact) 'full)
     ((member status '("waiting" "done" "error")) 'detail)
     ((equal status "busy") 'busy)
     (t 'line))))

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
LINES is a string or a list of strings.  Cut text ends with an ellipsis."
  (let* ((indent (make-string (length label) ?\s))
         (text-width (max 1 (- width (length label) 2)))
         (source (if (listp lines)
                     lines
                   (list (replace-regexp-in-string "[\n\r]+" " " lines))))
         (wrapped (cl-mapcan
                   (lambda (line)
                     (split-string (agent-monitor-dashboard--wrap-text line text-width)
                                   "\n" t))
                   source))
         (shown (seq-take wrapped max-lines)))
    (when (and shown (> (length wrapped) max-lines))
      (setcar (last shown) (concat (car (last shown)) " …")))
    (insert (propertize label 'face 'agent-monitor-label) (or (car shown) "") "\n")
    (dolist (line (cdr shown))
      (insert indent line "\n"))))

(defun agent-monitor-dashboard--render-session (session width)
  "Render SESSION as a card into the current buffer.
WIDTH is the available window width.  The card's shape follows
`agent-monitor-dashboard--card-format'."
  (let* ((shape (agent-monitor-dashboard--card-format session))
         (status (agent-monitor-session-status session))
         (has-buffer (agent-monitor-session-vterm-buffer session))
         (status-face (if has-buffer
                          (agent-monitor-dashboard--status-face status)
                        'agent-monitor-no-buffer))
         (title (or (agent-monitor-session-title session) ""))
         (cwd (abbreviate-file-name (or (agent-monitor-session-cwd session) "")))
         (model (or (agent-monitor-session-model session) ""))
         (prompt (or (agent-monitor-session-last-prompt session) ""))
         (activity (agent-monitor-session-activity session))
         (reply (agent-monitor-session-last-reply session))
         (start (point)))
    ;; Line 1: [STATUS PROGRESS% ELAPSED] type: title
    (insert (agent-monitor-dashboard--label-string
             status (agent-monitor-session-state-since session) status-face
             (agent-monitor-session-progress session))
            " "
            (propertize (or (agent-monitor-session-type session) "") 'face 'agent-monitor-label)
            ": "
            (propertize (if (string-empty-p title)
                            (or (agent-monitor-session-name session) "")
                          title)
                        'face 'agent-monitor-session-name)
            "\n")
    (pcase shape
      ('full
       (insert (propertize "Path: " 'face 'agent-monitor-label) cwd "\n")
       (unless (string-empty-p model)
         (insert (propertize "Model: " 'face 'agent-monitor-label) model "\n"))
       (when (and activity (not (string-empty-p activity)))
         (agent-monitor-dashboard--insert-field "Now: " activity width 2))
       (when (and reply (equal status "done"))
         (agent-monitor-dashboard--insert-field
          "Reply: " (agent-monitor-dashboard--reply-lines reply) width 3))
       (agent-monitor-dashboard--insert-field
        "Prompt: " (if (string-empty-p prompt) "(none)" prompt) width 3))
      ('detail
       (insert (propertize "Path: " 'face 'agent-monitor-label) cwd "\n")
       (when (and activity (not (string-empty-p activity))
                  (member status '("waiting" "error")))
         (agent-monitor-dashboard--insert-field "Now: " activity width 2))
       (when (and reply (equal status "done"))
         (agent-monitor-dashboard--insert-field
          "Reply: " (agent-monitor-dashboard--reply-lines reply) width 3))
       (unless (string-empty-p prompt)
         (agent-monitor-dashboard--insert-field "Prompt: " prompt width 1)))
      ('busy
       (when (and activity (not (string-empty-p activity)))
         (agent-monitor-dashboard--insert-field "Now: " activity width 1))))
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
    ;; Tint the cards that want a look; existing foreground faces win.
    (let ((tint (pcase status
                  ("waiting" 'agent-monitor-card-asking)
                  ("done" 'agent-monitor-card-done))))
      (when tint
        (add-face-text-property start (point) tint t)))
    ;; Tag the entire region with the session
    (put-text-property start (point) 'agent-monitor-session session)))

(defun agent-monitor-dashboard--insert-keybinding-hint (sep-width)
  "Insert the keybinding hint lines, underlined by a rule of SEP-WIDTH."
  (dolist (row agent-monitor-dashboard--keybinding-hint)
    (insert (propertize
             (mapconcat (lambda (kv)
                          (concat (propertize (car kv) 'face 'agent-monitor-help-key)
                                  ":" (cdr kv)))
                        row
                        "  ")
             'face 'agent-monitor-label)
            "\n"))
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
    (agent-monitor-dashboard--insert-keybinding-hint sep-width)
    (if (null sessions)
        (insert (propertize "No active AI agent sessions found.\n"
                            'face 'agent-monitor-label))
      (let* ((stale (cl-remove-if-not #'agent-monitor-dashboard--stale-p sessions))
             (shown (if agent-monitor-dashboard--show-stale
                        sessions
                      (cl-remove-if #'agent-monitor-dashboard--stale-p sessions)))
             (prev-format nil))
        (dolist (session shown)
          ;; One-line cards in a row need no rule between them.
          (let ((shape (agent-monitor-dashboard--card-format session)))
            (when (and prev-format
                       (not (and (eq shape 'line) (eq prev-format 'line))))
              (insert (propertize (make-string sep-width ?─)
                                  'face 'agent-monitor-separator)
                      "\n"))
            (setq prev-format shape))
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
        (count-total (length sessions)))
    (setq header-line-format
          (let* ((counts (format " AI Sessions: %d total | %d busy | %d idle | %d done"
                                 count-total count-busy count-idle count-done))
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
  "Schedule one redraw for a reported status change in vterm BUFFER."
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
  (add-hook 'agent-monitor-osc-change-functions #'agent-monitor-dashboard--on-osc-change))

(defun agent-monitor-dashboard--stop-timer ()
  "Stop the refresh, tick, and pending OSC redraw timers."
  (dolist (sym '(agent-monitor-dashboard--timer
                 agent-monitor-dashboard--activity-timer
                 agent-monitor-dashboard--tick-timer
                 agent-monitor-dashboard--osc-timer))
    (when (timerp (symbol-value sym))
      (cancel-timer (symbol-value sym)))
    (set sym nil))
  (remove-hook 'agent-monitor-osc-change-functions #'agent-monitor-dashboard--on-osc-change))

(defun agent-monitor-goto-buffer ()
  "Switch to the vterm buffer for the session at point."
  (interactive)
  (let* ((session (agent-monitor-dashboard--session-at-point))
         (buf (and session (agent-monitor-session-vterm-buffer session))))
    (if buf
        (switch-to-buffer buf)
      (message "No vterm buffer linked to this session"))))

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
  "Open the vterm buffer for the session at point in another window.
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
      (message "No vterm buffer linked to this session"))))

(defvar agent-monitor-dashboard--prompt-history nil
  "Minibuffer history of prompts sent with `agent-monitor-send-prompt'.")

(defconst agent-monitor-dashboard--prompt-ready-statuses '("idle" "done")
  "Statuses in which an agent takes a prompt from the dashboard.
In other states typed text could land in a pending question.")

(defun agent-monitor-dashboard--prompt-refusal (session)
  "Return why SESSION cannot take a prompt now, or nil if it can."
  (let ((buf (and session (agent-monitor-session-vterm-buffer session))))
    (cond
     ((not session) "No session at point")
     ((not (buffer-live-p buf)) "No vterm buffer linked to this session")
     (t (let ((status (agent-monitor-data-current-status session)))
          (unless (member status agent-monitor-dashboard--prompt-ready-statuses)
            (format "Not sent: the agent is %s (only IDLE or DONE takes a prompt)"
                    (upcase status))))))))

(defun agent-monitor-dashboard--send-prompt-to (session)
  "Read a one-line prompt and send it to SESSION's agent.
Only an agent that last reported IDLE or DONE over OSC 7501 takes it;
the state is checked again after the prompt is read.  Newlines in the
prompt become spaces, since a newline would submit it part way.
Return non-nil when the prompt was sent."
  (let ((refusal (agent-monitor-dashboard--prompt-refusal session)))
    (if refusal
        (progn (message "%s" refusal) nil)
      (let* ((buf (agent-monitor-session-vterm-buffer session))
             (prompt (read-string
                      (format "Prompt to %s in %s: "
                              (agent-monitor-session-type session)
                              (abbreviate-file-name
                               (or (agent-monitor-session-cwd session) "?")))
                      nil 'agent-monitor-dashboard--prompt-history))
             (text (string-trim (replace-regexp-in-string "[\r\n]+" " " prompt))))
        (setq refusal (agent-monitor-dashboard--prompt-refusal session))
        (cond
         ((string-empty-p text) (message "Nothing sent") nil)
         (refusal (message "%s" refusal) nil)
         (t (with-current-buffer buf
              (vterm-send-string text)
              (vterm-send-return))
            (message "Sent to %s" (buffer-name buf))
            t))))))

(defun agent-monitor-send-prompt ()
  "Send a one-line prompt to the agent of the session at point.
See `agent-monitor-dashboard--send-prompt-to' for when it is sent."
  (interactive)
  (agent-monitor-dashboard--send-prompt-to
   (agent-monitor-dashboard--session-at-point)))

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

(defun agent-monitor-show-detail ()
  "Show detailed transcript for the session at point."
  (interactive)
  (let ((session (agent-monitor-dashboard--session-at-point)))
    (if (not session)
        (message "No session at point")
      (let ((detail (agent-monitor-data--get-detail session))
            (buf (get-buffer-create "*agent-monitor-detail*")))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert detail))
          (goto-char (point-min))
          (special-mode)
          (local-set-key (kbd "q") (lambda () (interactive) (quit-window t))))
        (switch-to-buffer buf)))))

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
    (define-key map (kbd "D") #'agent-monitor-show-detail)
    (define-key map (kbd "g") #'agent-monitor-dashboard-revert)
    (define-key map (kbd "n") #'agent-monitor-next-session)
    (define-key map (kbd "p") #'agent-monitor-prev-session)
    (define-key map (kbd "i") #'agent-monitor-dashboard-toggle-quiet-idle)
    (define-key map (kbd "v") #'agent-monitor-dashboard-toggle-compact)
    (define-key map (kbd "R") #'agent-monitor-resume)
    (define-key map (kbd "s") #'agent-monitor-send-prompt)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `agent-monitor-dashboard-mode'.")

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
