;;; agent-monitor-resume.el --- Resume past agent sessions in a terminal  -*- lexical-binding: t; -*-

;;; Commentary:
;; `agent-monitor-resume' lists recent Claude Code, Codex, and agy
;; sessions from every configured account (Claude config dir /
;; CODEX_HOME / agy data dir), and
;; resumes the chosen one in a new terminal (vterm or ghostel, see
;; `agent-monitor-resume-terminal') in its working directory,
;; launched with the command that account uses (for example a shell
;; alias that sets CLAUDE_CONFIG_DIR).  A session that is running in a
;; terminal right now is offered as a jump to that buffer instead, so one
;; conversation never runs in two terminals.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'agent-monitor-data)

(defvar agent-monitor-claude-config-dirs)
(defvar agent-monitor-codex-homes)
(defvar agent-monitor-agy-dirs)
(defvar agent-monitor-dashboard--sessions)
(declare-function agent-monitor-claude--transcript-path "agent-monitor-claude")
(declare-function agent-monitor-codex--sqlite "agent-monitor-codex")
(declare-function agent-monitor-codex--db-file "agent-monitor-codex")
(declare-function agent-monitor-agy--conversations "agent-monitor-agy")
(declare-function agent-monitor-agy--read-history "agent-monitor-agy")
(declare-function vterm-other-window "vterm")
(declare-function ghostel-create "ghostel")

(defcustom agent-monitor-resume-commands
  '(("~/.claude" . "claude")
    ("~/.codex" . "codex")
    ("~/.gemini/antigravity-cli" . "agy"))
  "Alist of (DIRECTORY . COMMAND) used to resume sessions.
DIRECTORY is a Claude config dir (see `agent-monitor-claude-config-dirs'),
a CODEX_HOME (see `agent-monitor-codex-homes'), or an agy data dir (see
`agent-monitor-agy-dirs').  COMMAND starts that agent
with that directory, for example a shell alias such as
\"claude-personal\".  Sessions from directories missing here are not
listed."
  :type '(alist :key-type directory :value-type string)
  :group 'agent-monitor)

(defcustom agent-monitor-resume-days 30
  "Only sessions active within this many days are listed."
  :type 'integer
  :group 'agent-monitor)

(defcustom agent-monitor-resume-send-delay 1.0
  "Seconds to wait after opening a terminal before typing the resume command."
  :type 'number
  :group 'agent-monitor)

(defcustom agent-monitor-resume-terminal 'vterm
  "Terminal in which `agent-monitor-resume' starts a session."
  :type '(choice (const :tag "vterm" vterm)
                 (const :tag "ghostel" ghostel))
  :group 'agent-monitor)

;;; --- Candidates ---

(defun agent-monitor-resume--command-for (dir)
  "Return the resume command configured for DIR, or nil."
  (let ((target (file-name-as-directory (expand-file-name dir))))
    (cdr (cl-find-if (lambda (cell)
                       (equal (file-name-as-directory (expand-file-name (car cell)))
                              target))
                     agent-monitor-resume-commands))))

(defun agent-monitor-resume--account (dir)
  "Return a short account label for DIR, e.g. \"personal\" for ~/.claude_personal.
The default directory of each agent is \"default\"."
  (let ((base (file-name-nondirectory (directory-file-name (expand-file-name dir)))))
    (if (string-match "\\`\\(?:\\.claude\\|\\.codex\\|antigravity-cli\\)_?\\(.*\\)\\'" base)
        (let ((name (match-string 1 base)))
          (if (string-empty-p name) "default" name))
      base)))

(defun agent-monitor-resume--claude-sessions (dir since)
  "Return Claude sessions of config DIR active after SINCE (epoch seconds).
Read from DIR/history.jsonl, which logs each prompt with its session id,
project directory, and time.  Each session is a plist with :agent :dir
:id :cwd :time :label, where :label is its last prompt that is not a
slash command.  Sessions whose transcript is gone cannot be resumed and
are skipped."
  (let ((file (expand-file-name "history.jsonl" (expand-file-name dir)))
        (table (make-hash-table :test 'equal)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (not (eobp))
          (let ((line (buffer-substring-no-properties
                       (line-beginning-position) (line-end-position))))
            (condition-case nil
                (let* ((obj (json-parse-string line :object-type 'alist
                                               :null-object nil))
                       (sid (alist-get 'sessionId obj))
                       (cwd (alist-get 'project obj))
                       (ts (alist-get 'timestamp obj))
                       (time (and (numberp ts) (/ ts 1000.0)))
                       (text (string-trim (or (alist-get 'display obj) ""))))
                  (when (and (stringp sid) (stringp cwd) time (> time since))
                    (let ((old (gethash sid table)))
                      (puthash sid
                               (list :agent "claude" :dir dir :id sid :cwd cwd
                                     :time (max time (or (plist-get old :time) 0))
                                     :label (if (or (string-empty-p text)
                                                    (string-prefix-p "/" text))
                                                (or (plist-get old :label) text)
                                              text))
                               table))))
              (error nil)))
          (forward-line 1))))
    (let (result)
      (maphash
       (lambda (sid s)
         (when (or (not (fboundp 'agent-monitor-claude--transcript-path))
                   (let ((agent-monitor-claude-config-dirs (list dir)))
                     (file-readable-p
                      (agent-monitor-claude--transcript-path (plist-get s :cwd) sid))))
           (push s result)))
       table)
      result)))

(defun agent-monitor-resume--codex-sessions (home since)
  "Return interactive Codex sessions of HOME updated after SINCE (epoch seconds).
Each is a plist like those of `agent-monitor-resume--claude-sessions'."
  (when (fboundp 'agent-monitor-codex--sqlite)
    (let ((out (agent-monitor-codex--sqlite
                (agent-monitor-codex--db-file home "state_5.sqlite")
                (format "SELECT id, cwd, updated_at, replace(replace(COALESCE(name, title), char(10), ' '), char(9), ' ') FROM threads WHERE source = 'cli' AND archived = 0 AND updated_at > %d ORDER BY updated_at DESC;"
                        (floor since)))))
      (when out
        (delq nil
              (mapcar (lambda (line)
                        (let ((parts (split-string line "\t")))
                          (when (>= (length parts) 4)
                            (list :agent "codex" :dir home :id (nth 0 parts)
                                  :cwd (nth 1 parts)
                                  :time (string-to-number (nth 2 parts))
                                  :label (nth 3 parts)))))
                      (split-string out "\n" t)))))))

(defconst agent-monitor-resume--agy-input-slack 5
  "Seconds a prompt in agy's history.jsonl and the last prompt time in
its conversation_summaries.db may differ and still be the same prompt.")

(defun agent-monitor-resume--agy-sessions (dir since)
  "Return interactive agy sessions of DIR updated after SINCE (epoch seconds).
Each is a plist like those of `agent-monitor-resume--claude-sessions'.
A conversation counts as interactive when history.jsonl, which only
the terminal interface writes, has a prompt of it; this leaves out
print-mode runs such as agy-request.  agy logs the first prompt of a
conversation without its id, so a prompt without one belongs to the
conversation in the same directory whose last prompt was at that time.
The label is the conversation's title, or its last prompt when it has
none."
  (when (fboundp 'agent-monitor-agy--conversations)
    (let ((history (make-hash-table :test 'equal))
          (convs (agent-monitor-agy--conversations dir since))
          result)
      (dolist (e (agent-monitor-agy--read-history dir))
        (let ((id (or (plist-get e :id)
                      (plist-get
                       (cl-find-if
                        (lambda (c)
                          (and (equal (plist-get c :cwd) (plist-get e :cwd))
                               (<= (abs (- (plist-get c :input-time) (plist-get e :time)))
                                   agent-monitor-resume--agy-input-slack)))
                        convs)
                       :id))))
          (when id
            (let ((old (gethash id history)))
              (puthash id
                       (cons (max (plist-get e :time) (or (car old) 0))
                             (if (or (plist-get e :slash)
                                     (string-empty-p (plist-get e :text)))
                                 (cdr old)
                               (plist-get e :text)))
                       history)))))
      (dolist (c convs)
        (let ((h (gethash (plist-get c :id) history))
              (title (plist-get c :title)))
          (when (and h (plist-get c :cwd))
            (push (list :agent "agy" :dir dir :id (plist-get c :id)
                        :cwd (plist-get c :cwd)
                        :time (max (plist-get c :time) (car h))
                        :label (if (string-empty-p title)
                                   (or (cdr h) (plist-get c :preview))
                                 title))
                  result))))
      result)))

(defun agent-monitor-resume--running-buffer (session)
  "Return the terminal buffer where SESSION runs now, or nil.
Uses the sessions last collected for the dashboard."
  (let ((live (cl-find-if
               (lambda (s)
                 (and (equal (agent-monitor-session-type s) (plist-get session :agent))
                      (equal (agent-monitor-session-session-id s) (plist-get session :id))))
               (bound-and-true-p agent-monitor-dashboard--sessions))))
    (and live
         (buffer-live-p (agent-monitor-session-vterm-buffer live))
         (agent-monitor-session-vterm-buffer live))))

(defun agent-monitor-resume--sessions ()
  "Return resumable sessions of every configured account, newest first."
  (let ((since (- (float-time) (* 86400 agent-monitor-resume-days)))
        result)
    (dolist (dir (bound-and-true-p agent-monitor-claude-config-dirs))
      (when (agent-monitor-resume--command-for dir)
        (setq result (nconc (agent-monitor-resume--claude-sessions dir since) result))))
    (dolist (home (bound-and-true-p agent-monitor-codex-homes))
      (when (agent-monitor-resume--command-for home)
        (setq result (nconc (agent-monitor-resume--codex-sessions home since) result))))
    (dolist (dir (bound-and-true-p agent-monitor-agy-dirs))
      (when (agent-monitor-resume--command-for dir)
        (setq result (nconc (agent-monitor-resume--agy-sessions dir since) result))))
    (sort result (lambda (a b) (> (plist-get a :time) (plist-get b :time))))))

(defun agent-monitor-resume--shorten-path (path width)
  "Return PATH abbreviated to WIDTH columns, keeping its end (the project)."
  (let ((p (abbreviate-file-name path)))
    (if (<= (string-width p) width)
        p
      (let* ((mark "…")
             (keep (max 0 (- width (string-width mark)))))
        (concat mark (substring p (- (length p) keep)))))))

(defun agent-monitor-resume--candidate (session &optional account-width)
  "Return the completion string for SESSION.
ACCOUNT-WIDTH pads the account column so all candidates line up."
  (let ((running (agent-monitor-resume--running-buffer session)))
    (format (format "%%-%ds %%-6s %%-28s %%s  %%s%%s" (or account-width 12))
            (format "[%s]" (agent-monitor-resume--account (plist-get session :dir)))
            (plist-get session :agent)
            (agent-monitor-resume--shorten-path (plist-get session :cwd) 28)
            (format-time-string "%m/%d %H:%M" (plist-get session :time))
            (if running (propertize "(running) " 'face 'agent-monitor-status-busy) "")
            (truncate-string-to-width
             (replace-regexp-in-string "[\n\r\t]+" " " (or (plist-get session :label) ""))
             60 nil nil "…"))))

(defun agent-monitor-resume--command (session)
  "Return the shell command that resumes SESSION."
  (let ((cmd (agent-monitor-resume--command-for (plist-get session :dir)))
        (id (shell-quote-argument (plist-get session :id))))
    (if (equal (plist-get session :agent) "codex")
        (format "%s resume %s" cmd id)
      (format "%s --resume %s" cmd id))))

;;; --- Command ---

(defun agent-monitor-resume--open-terminal ()
  "Open a new terminal in another window and return its buffer.
The terminal is the one `agent-monitor-resume-terminal' names; it starts
in `default-directory'."
  (pcase agent-monitor-resume-terminal
    ('ghostel
     (require 'ghostel)
     (ghostel-create nil t))
    (_
     (require 'vterm)
     (vterm-other-window t))))

;;;###autoload
(defun agent-monitor-resume ()
  "Pick a recent agent session from any account and resume it in a terminal.
The terminal is the one `agent-monitor-resume-terminal' names.  A session
already running in a terminal is shown there instead."
  (interactive)
  (require 'agent-monitor-claude)
  (require 'agent-monitor-codex)
  (require 'agent-monitor-agy)
  (let* ((sessions (agent-monitor-resume--sessions))
         (account-width
          (apply #'max 0 (mapcar (lambda (s)
                                   (+ 2 (string-width
                                         (agent-monitor-resume--account (plist-get s :dir)))))
                                 sessions)))
         (table (mapcar (lambda (s)
                          (cons (agent-monitor-resume--candidate s account-width) s))
                        sessions)))
    (unless table
      (user-error "No resumable sessions in the last %d days (see `agent-monitor-resume-commands')"
                  agent-monitor-resume-days))
    (let* ((choice (completing-read
                    "Resume session: "
                    (lambda (string pred action)
                      (if (eq action 'metadata)
                          '(metadata (display-sort-function . identity)
                                     (cycle-sort-function . identity))
                        (complete-with-action action table string pred)))
                    nil t))
           (session (cdr (assoc choice table)))
           (running (and session (agent-monitor-resume--running-buffer session)))
           (cwd (and session (plist-get session :cwd))))
      (cond
       ((null session) (user-error "No session selected"))
       (running (pop-to-buffer running))
       ((not (file-directory-p cwd))
        (user-error "Directory no longer exists: %s" cwd))
       (t
        (let* ((command (agent-monitor-resume--command session))
               (buf (let ((default-directory (file-name-as-directory cwd)))
                      (agent-monitor-resume--open-terminal))))
          ;; Give the shell time to start so the typed command is not lost.
          (run-at-time agent-monitor-resume-send-delay nil
                       (lambda ()
                         (when (buffer-live-p buf)
                           (agent-monitor-data-send buf command))))
          (message "Resuming: %s" command)))))))

(provide 'agent-monitor-resume)
;;; agent-monitor-resume.el ends here
