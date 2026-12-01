;;; agent-monitor-codex.el --- Codex provider for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Implements the Codex provider: async process detection via ps/lsof
;; and SQLite-based session info retrieval.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'agent-monitor-data)

(defcustom agent-monitor-codex-homes '("~/.codex")
  "CODEX_HOME directories to read Codex session data from.
List every directory you run Codex with (for example one per account),
in the same way as `agent-monitor-claude-config-dirs'."
  :type '(repeat directory)
  :group 'agent-monitor)

(defconst agent-monitor-codex--state-db "state_5.sqlite")
(defconst agent-monitor-codex--history-db "thread_history_1.sqlite")

(defvar agent-monitor-codex--thread-homes (make-hash-table :test 'equal)
  "Thread id -> the CODEX_HOME whose database holds it.")

;;; --- SQLite access ---

(defun agent-monitor-codex--db-file (home name)
  "Return the path of database NAME in Codex HOME."
  (expand-file-name name (expand-file-name home)))

(defun agent-monitor-codex--sqlite-uri (path)
  "Return a read-only SQLite URI for PATH that never writes beside it.
A database with a -wal file is opened read-only so committed WAL pages
are seen.  Without one, read-only mode cannot create the -shm file a
WAL-mode database needs, so open it immutable instead."
  (let ((escaped (replace-regexp-in-string
                  "[%?# ]"
                  (lambda (c) (format "%%%02X" (string-to-char c)))
                  path)))
    (if (file-exists-p (concat path "-wal"))
        (concat "file:" escaped "?mode=ro")
      (concat "file:" escaped "?immutable=1"))))

(defun agent-monitor-codex--sqlite (path sql)
  "Run SQL against the database at PATH read-only.
Return the trimmed output, or nil on failure or empty output."
  (when (file-readable-p path)
    (with-temp-buffer
      (when (and (zerop (call-process "sqlite3" nil t nil
                                      "-separator" "\t"
                                      (agent-monitor-codex--sqlite-uri path)
                                      sql))
                 (> (buffer-size) 0))
        (string-trim (buffer-string))))))

(defun agent-monitor-codex--sql-quote (s)
  "Quote S as an SQL string literal."
  (concat "'" (replace-regexp-in-string "'" "''" s) "'"))

;;; --- Async session discovery ---

(defun agent-monitor-codex--get-sessions-async (callback)
  "Detect running Codex processes asynchronously.
Call CALLBACK with a list of alists containing pid and cwd.
Return the process object for cancellation management."
  (let ((buf (generate-new-buffer " *agent-monitor-codex*")))
    (make-process
     :name "agent-monitor-codex-detect"
     :buffer buf
     :command '("sh" "-c"
                ;; Exclude processes with no controlling terminal (TTY
                ;; "?"/"??"): these are background services such as the
                ;; Codex app-server daemon, not interactive CLI sessions
                ;; running in a vterm buffer.
                "data=$(ps -eo pid,ppid,tty,comm | awk '$3 !~ /^\\?/ && $4 ~ /\\/codex$/ {print $1, $2}'); echo \"$data\" | awk '{if ($1!=\"\") {ppid[$1]=$2; is[$1]=1}} END{for (p in is) if (!(ppid[p] in is)) print p}' | while read pid; do cwd=$(lsof -a -d cwd -p \"$pid\" -F n 2>/dev/null | grep '^n/' | sed 's/^n//'); [ -n \"$cwd\" ] && echo \"$pid $cwd\"; done")
     :sentinel
     (lambda (proc _event)
       (when (memq (process-status proc) '(exit signal))
         (unwind-protect
             (funcall callback
                      (when (and (zerop (process-exit-status proc))
                                 (buffer-live-p (process-buffer proc)))
                        (with-current-buffer (process-buffer proc)
                          (goto-char (point-min))
                          (let (results)
                            (while (not (eobp))
                              (when (looking-at "\\([0-9]+\\) \\(.+\\)")
                                (push `((pid . ,(string-to-number (match-string 1)))
                                        (cwd . ,(match-string 2))
                                        (status . "running"))
                                      results))
                              (forward-line 1))
                            (nreverse results)))))
           (when (buffer-live-p (process-buffer proc))
             (kill-buffer (process-buffer proc)))))))))

;;; --- Status from vterm buffer name ---

(defconst agent-monitor-codex--spinner-re "[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]"
  "Braille frames Codex puts in the default activity title while a task runs.")

(defun agent-monitor-codex--buffer-title (name)
  "Return the Codex terminal title inside vterm buffer NAME.
Strips a \"vterm: \" prefix and a leading \"#N \" buffer disambiguator."
  (let ((s (if (string-match "\\`vterm: \\(.+\\)" name)
               (match-string 1 name)
             name)))
    (if (string-match "\\`#[0-9]+ \\(.+\\)" s)
        (match-string 1 s)
      s)))

(defun agent-monitor-codex--status-word (segment)
  "Return Ready/Working/Thinking/Starting/Waiting if SEGMENT is that run-state.
A project name that is exactly one of those words is treated as the run-state."
  (let ((s (string-trim
            (replace-regexp-in-string agent-monitor-codex--spinner-re "" segment))))
    (when (string-match
           "\\`\\(?:codex[[:space:]]+\\)?\\(Ready\\|Working\\|Thinking\\|Starting\\|Waiting\\)\\(?:\\.\\.\\.\\)?\\'"
           s)
      (match-string 1 s))))

(defun agent-monitor-codex--project-from-title (title)
  "Return the last title segment of TITLE, dropping a bare status word."
  (let* ((parts (split-string title " | " t "[ \t]+"))
         (last (or (car (last parts)) ""))
         (clean (string-trim
                 (replace-regexp-in-string agent-monitor-codex--spinner-re "" last))))
    (if (or (agent-monitor-codex--status-word clean)
            (string-match-p "Action Required" clean))
        ""
      clean)))

(defun agent-monitor-codex--run-state (title)
  "Return (status . project) when TITLE contains a run-state segment."
  (let (word)
    (dolist (part (split-string title " | " t))
      (setq word (or word (agent-monitor-codex--status-word part))))
    (when word
      (cons (if (equal word "Ready") "idle" "busy")
            (agent-monitor-codex--project-from-title title)))))

(defun agent-monitor-codex--parse-buffer-name (name)
  "Parse vterm buffer NAME for Codex status and project name.
Return (status . project), or nil when NAME is not a Codex title.

The default title (no `terminal_title` config) is activity plus the
project name: a braille spinner while a task runs, `Action Required`
while blocked on the user, and the project name alone when idle.
`run-state` words are recognized when that item is configured."
  (let ((title (agent-monitor-codex--buffer-title name)))
    (cond
     ((or (string-empty-p (string-trim title))
          (string-match-p "\\`\\*?vterminal\\(?:<[^>]+>\\)?\\*?\\'" title))
      nil)
     ((string-match-p "Action Required" title)
      (cons "waiting" (agent-monitor-codex--project-from-title title)))
     ((agent-monitor-codex--run-state title))
     ((string-match-p agent-monitor-codex--spinner-re title)
      (cons "busy" (agent-monitor-codex--project-from-title title)))
     (t (cons "idle" (string-trim title))))))

;;; --- Approval mode mapping ---

(defun agent-monitor-codex--map-approval-mode (mode)
  "Map Codex approval MODE to dashboard mode string."
  (cond
   ((equal mode "never") "plan")
   ((equal mode "untrusted") "acceptEdits")
   ((equal mode "on-request") "default")
   (t (or mode ""))))

;;; --- Thread query ---

(defvar agent-monitor-codex--enrich-cache (make-hash-table :test 'equal)
  "Cache keyed by cwd.
Values: (mtime session-id title model mode last-prompt rollout).")

(defun agent-monitor-codex--query-thread (cwd)
  "Find the most recent interactive Codex thread for CWD in every home.
Only `cli' threads count: `exec' runs (such as codex-request) and
subagent threads share the cwd but are not the session in the terminal.
Return an alist with session-id, title, model, mode, first-user-message,
and home, or nil."
  (let (best best-updated)
    (dolist (home agent-monitor-codex-homes)
      (let ((out (agent-monitor-codex--sqlite
                  (agent-monitor-codex--db-file home agent-monitor-codex--state-db)
                  (format "SELECT id, COALESCE(model, ''), COALESCE(name, title), approval_mode, replace(replace(first_user_message, char(10), ' '), char(9), ' '), updated_at, rollout_path FROM threads WHERE cwd = %s AND archived = 0 AND source = 'cli' ORDER BY updated_at DESC LIMIT 1;"
                          (agent-monitor-codex--sql-quote cwd)))))
        (when out
          (let ((parts (split-string (car (split-string out "\n")) "\t")))
            (when (>= (length parts) 7)
              (let ((updated (string-to-number (nth 5 parts))))
                (when (or (null best-updated) (> updated best-updated))
                  (setq best-updated updated
                        best `((session-id . ,(nth 0 parts))
                               (model . ,(nth 1 parts))
                               (title . ,(nth 2 parts))
                               (mode . ,(agent-monitor-codex--map-approval-mode (nth 3 parts)))
                               (first-user-message . ,(nth 4 parts))
                               (rollout . ,(nth 6 parts))
                               (home . ,home))))))))))
    (when best
      (puthash (alist-get 'session-id best) (alist-get 'home best)
               agent-monitor-codex--thread-homes))
    best))

;;; --- Last reply from the rollout file ---

(defconst agent-monitor-codex--rollout-tail-bytes 262144
  "How much of a rollout file's end to scan for the last finished turn.")

(defun agent-monitor-codex--read-last-reply (rollout)
  "Return the last agent message of the newest finished turn in ROLLOUT.
Codex writes a `task_complete' event carrying `last_agent_message' when
a turn ends.  Return nil when ROLLOUT is unreadable or has none."
  (when (and (stringp rollout) (file-readable-p rollout))
    (with-temp-buffer
      (let* ((size (file-attribute-size (file-attributes rollout)))
             (beg (max 0 (- size agent-monitor-codex--rollout-tail-bytes))))
        (insert-file-contents-literally rollout nil beg size)
        (decode-coding-region (point-min) (point-max) 'utf-8)
        (goto-char (point-max))
        (let (reply)
          (while (and (not reply)
                      (search-backward "\"task_complete\"" nil t))
            (let ((line (buffer-substring-no-properties
                         (line-beginning-position) (line-end-position))))
              (setq reply
                    (condition-case nil
                        (let* ((obj (json-parse-string line :object-type 'alist
                                                       :null-object nil))
                               (payload (alist-get 'payload obj))
                               (msg (alist-get 'last_agent_message payload)))
                          (and (equal (alist-get 'type payload) "task_complete")
                               (stringp msg)
                               (not (string-empty-p (string-trim msg)))
                               (string-trim msg)))
                      (error nil)))
              (beginning-of-line)))
          reply)))))

;;; --- Activity from the agent-monitor Codex hook ---

(defconst agent-monitor-codex--activity-dir "agent-monitor-activity"
  "Directory under each CODEX_HOME where hooks/codex-activity.sh writes.")

(defun agent-monitor-codex--read-activity-line (file)
  "Return (EVENT EPOCH PID SUMMARY) from the first line of FILE, or nil."
  (with-temp-buffer
    (insert-file-contents file nil 0 2048)
    (let ((parts (split-string (buffer-substring-no-properties
                                (point-min) (line-end-position))
                               "\t")))
      (when (>= (length parts) 4)
        (list (nth 0 parts) (string-to-number (nth 1 parts))
              (nth 2 parts) (string-trim (nth 3 parts)))))))

(defun agent-monitor-codex-activity (session)
  "Return what SESSION's Codex is doing, as recorded by its hook, or nil.
The hook writes one file per Codex session holding the event, its time,
the Codex pid, and a summary.  The record of SESSION's pid is used only
if it is no older than the current state, so a summary from a previous
turn never shows."
  (let ((pid (and (agent-monitor-session-pid session)
                  (number-to-string (agent-monitor-session-pid session))))
        (since (agent-monitor-session-state-since session))
        best)
    (when (and pid since)
      (dolist (home agent-monitor-codex-homes)
        (let ((dir (expand-file-name agent-monitor-codex--activity-dir
                                     (expand-file-name home))))
          (when (file-directory-p dir)
            (dolist (file (directory-files dir t "\\`[^.]"))
              (let ((rec (ignore-errors (agent-monitor-codex--read-activity-line file))))
                (when (and rec (equal (nth 2 rec) pid)
                           (or (null best) (> (nth 1 rec) (nth 1 best))))
                  (setq best rec)))))))
      (when (and best
                 (>= (nth 1 best) (floor since))
                 (not (string-empty-p (nth 3 best))))
        (nth 3 best)))))

;;; --- Last prompt from thread history ---

(defun agent-monitor-codex--query-prompts (thread-id limit)
  "Return up to LIMIT user messages of THREAD-ID, most recent first."
  (let ((home (and thread-id (gethash thread-id agent-monitor-codex--thread-homes))))
    (when home
      (let ((out (agent-monitor-codex--sqlite
                  (agent-monitor-codex--db-file home agent-monitor-codex--history-db)
                  (format "SELECT replace(json_extract(item_json, '$.content[0].text'), char(10), ' ') FROM thread_items WHERE thread_id = %s AND item_type = 'userMessage' ORDER BY rollout_ordinal DESC LIMIT %d;"
                          (agent-monitor-codex--sql-quote thread-id) limit))))
        (and out (split-string out "\n" t))))))

(defun agent-monitor-codex--query-last-prompt (thread-id)
  "Query the last user message for THREAD-ID from thread history.
Return the message text, or nil."
  (car (agent-monitor-codex--query-prompts thread-id 1)))

(defun agent-monitor-codex--newest-mtime ()
  "Return the newest mtime among the Codex database files of every home."
  (let (newest)
    (dolist (home agent-monitor-codex-homes)
      (dolist (name (list agent-monitor-codex--state-db agent-monitor-codex--history-db))
        (dolist (suffix '("" "-wal"))
          (let ((f (concat (agent-monitor-codex--db-file home name) suffix)))
            (when (file-exists-p f)
              (let ((mt (file-attribute-modification-time (file-attributes f))))
                (when (or (not newest) (time-less-p newest mt))
                  (setq newest mt))))))))
    newest))

(defun agent-monitor-codex-enrich (session)
  "Enrich SESSION with status/title from buffer name and data from SQLite."
  (let ((buf (agent-monitor-session-vterm-buffer session)))
    (when (and buf (buffer-live-p buf))
      (let ((parsed (agent-monitor-codex--parse-buffer-name (buffer-name buf))))
        (when parsed
          (setf (agent-monitor-session-status session) (car parsed))
          (setf (agent-monitor-session-status-source session) "title")
          (setf (agent-monitor-session-title session) (cdr parsed))))))
  (let* ((cwd (agent-monitor-session-cwd session))
         (mtime (agent-monitor-codex--newest-mtime))
         (cached (gethash cwd agent-monitor-codex--enrich-cache)))
    (if (and cached mtime (equal (car cached) mtime))
        (let ((data (cdr cached)))
          (setf (agent-monitor-session-session-id session) (nth 0 data))
          (setf (agent-monitor-session-title session) (nth 1 data))
          (setf (agent-monitor-session-model session) (nth 2 data))
          (setf (agent-monitor-session-mode session) (nth 3 data))
          (setf (agent-monitor-session-last-prompt session) (nth 4 data))
          (setf (agent-monitor-session-last-reply session)
                (agent-monitor-codex--read-last-reply (nth 5 data))))
      (let ((info (agent-monitor-codex--query-thread cwd)))
        (if info
            (let* ((sid (alist-get 'session-id info))
                   (title (or (alist-get 'title info) ""))
                   (model (or (alist-get 'model info) ""))
                   (mode (or (alist-get 'mode info) ""))
                   (last-prompt (or (agent-monitor-codex--query-last-prompt sid)
                                    (alist-get 'first-user-message info)
                                    ""))
                   (rollout (alist-get 'rollout info)))
              (setf (agent-monitor-session-session-id session) sid)
              (setf (agent-monitor-session-title session) title)
              (setf (agent-monitor-session-model session) model)
              (setf (agent-monitor-session-mode session) mode)
              (setf (agent-monitor-session-last-prompt session) last-prompt)
              ;; Read on every enrich: the rollout changes without the DB mtime.
              (setf (agent-monitor-session-last-reply session)
                    (agent-monitor-codex--read-last-reply rollout))
              (puthash cwd (cons mtime (list sid title model mode last-prompt rollout))
                       agent-monitor-codex--enrich-cache))
          (setf (agent-monitor-session-last-prompt session) "(not available)"))))))

;;; --- Recent prompts for detail view ---

(defun agent-monitor-codex--query-recent-prompts (thread-id &optional limit)
  "Query recent user messages for THREAD-ID from thread history.
Return a list of message strings, most recent first.  LIMIT defaults to 10."
  (agent-monitor-codex--query-prompts thread-id (or limit 10)))

;;; --- Detail ---

(defun agent-monitor-codex-detail (session)
  "Return a detailed string for SESSION with recent prompts."
  (let* ((sid (agent-monitor-session-session-id session))
         (prompts (when sid (agent-monitor-codex--query-recent-prompts sid))))
    (with-temp-buffer
      (insert (format "Session: %s\n" (or (agent-monitor-session-name session) "codex")))
      (insert (format "Status:  %s\n" (or (agent-monitor-session-status session) "unknown")))
      (insert (format "CWD:     %s\n" (or (agent-monitor-session-cwd session) "N/A")))
      (insert (format "Title:   %s\n" (or (agent-monitor-session-title session) "N/A")))
      (insert (format "Model:   %s\n" (or (agent-monitor-session-model session) "N/A")))
      (insert (format "Mode:    %s\n" (or (agent-monitor-session-mode session) "N/A")))
      (insert (format "PID:     %d\n" (agent-monitor-session-pid session)))
      (insert "\n--- Recent Prompts ---\n\n")
      (if prompts
          (dolist (p (nreverse prompts))
            (insert (format ">> %s\n\n"
                            (truncate-string-to-width p 200 nil nil "..."))))
        (insert "(no prompts found)\n"))
      (buffer-string))))

;;; --- Auto-register ---

(agent-monitor-register-provider
 '(:name "codex"
   :get-sessions-async agent-monitor-codex--get-sessions-async
   :enrich agent-monitor-codex-enrich
   :detail agent-monitor-codex-detail
   :activity agent-monitor-codex-activity))

(provide 'agent-monitor-codex)
;;; agent-monitor-codex.el ends here
