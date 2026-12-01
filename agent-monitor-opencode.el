;;; agent-monitor-opencode.el --- OpenCode provider for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Implements the OpenCode provider: async process detection via ps/lsof
;; and SQLite-based session info retrieval from OpenCode's own database
;; (~/.local/share/opencode/opencode.db by default).  Unlike the Codex
;; and Cursor providers, busy/idle status is derived directly from the
;; database (whether the most recent message has finished), so no
;; terminal-title configuration is required to see live status.
;;
;; The database has no record of a pending tool-permission request --
;; that only exists in the running process's memory -- and OpenCode's
;; terminal title does not change with status either, so busy/idle/done
;; is all that can be inferred from files on disk.  To also detect the
;; "asking" (permission pending) state, install the companion OpenCode
;; plugin (opencode-plugin/agent-monitor-status.js, or M-x
;; agent-monitor-opencode-install-plugin), which hooks OpenCode's internal
;; event bus and writes live status to `agent-monitor-opencode-status-dir'.
;; This provider works without it, just without "asking" support.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'agent-monitor-data)

(defcustom agent-monitor-opencode-db-path
  (expand-file-name "opencode/opencode.db"
                     (or (getenv "XDG_DATA_HOME")
                         (expand-file-name ".local/share" (getenv "HOME"))))
  "Path to OpenCode's SQLite database."
  :type 'file
  :group 'agent-monitor)

(defcustom agent-monitor-opencode-status-dir
  (expand-file-name "opencode/agent-monitor-status"
                     (or (getenv "XDG_DATA_HOME")
                         (expand-file-name ".local/share" (getenv "HOME"))))
  "Directory where the agent-monitor-status OpenCode plugin writes live
busy/idle/asking status, one JSON file per working directory.  See
`agent-monitor-opencode-install-plugin'.  Without the plugin installed,
this provider falls back to database-only busy/idle detection and
cannot show the \"asking\" (permission pending) state at all."
  :type 'directory
  :group 'agent-monitor)

(defcustom agent-monitor-opencode-plugin-dir
  (expand-file-name "opencode/plugins"
                     (or (getenv "XDG_CONFIG_HOME")
                         (expand-file-name ".config" (getenv "HOME"))))
  "OpenCode's global plugin directory.
Files placed here are loaded automatically by every OpenCode session.
See https://opencode.ai/docs/plugins/."
  :type 'directory
  :group 'agent-monitor)

(defconst agent-monitor-opencode--plugin-source
  (expand-file-name
   "opencode-plugin/agent-monitor-status.js"
   (file-name-directory (or load-file-name buffer-file-name default-directory)))
  "Path to the bundled agent-monitor-status OpenCode plugin source.")

;;;###autoload
(defun agent-monitor-opencode-install-plugin ()
  "Install the agent-monitor-status OpenCode plugin.
Copies it into `agent-monitor-opencode-plugin-dir', which enables \"asking\"
\(permission pending) status detection for the OpenCode provider.
OpenCode only loads global plugins at startup, so restart any running
OpenCode sessions afterwards for this to take effect."
  (interactive)
  (unless (file-readable-p agent-monitor-opencode--plugin-source)
    (user-error "Bundled plugin not found at %s" agent-monitor-opencode--plugin-source))
  (make-directory agent-monitor-opencode-plugin-dir t)
  (let ((dest (expand-file-name "agent-monitor-status.js" agent-monitor-opencode-plugin-dir)))
    (copy-file agent-monitor-opencode--plugin-source dest t)
    (message "Installed %s -- restart OpenCode sessions to pick it up" dest)))

;;; --- Async process discovery ---

(defun agent-monitor-opencode--get-sessions-async (callback)
  "Detect running OpenCode processes asynchronously.
Call CALLBACK with a list of alists containing pid and cwd.
Return the process object for cancellation management."
  (let ((buf (generate-new-buffer " *agent-monitor-opencode*")))
    (make-process
     :name "agent-monitor-opencode-detect"
     :buffer buf
     :command '("sh" "-c"
                "ps -eo pid,comm | awk '{c=$2; sub(/^.*\\//, \"\", c); if (c == \"opencode\") print $1}' | while read pid; do cwd=$(lsof -a -d cwd -p \"$pid\" -F n 2>/dev/null | grep '^n/' | sed 's/^n//'); [ -n \"$cwd\" ] && echo \"$pid $cwd\"; done")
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

;;; --- SQLite helpers ---

(defun agent-monitor-opencode--db-query (sql)
  "Run SQL against the OpenCode database with JSON output.
Return the parsed JSON array (as a list of alists), or nil."
  (when (file-readable-p agent-monitor-opencode-db-path)
    (with-temp-buffer
      (let ((ret (call-process "sqlite3" nil t nil
                                "-readonly" "-json"
                                agent-monitor-opencode-db-path sql)))
        (when (and (zerop ret) (> (buffer-size) 0))
          (condition-case nil
              (json-parse-string (buffer-string)
                                  :object-type 'alist :array-type 'list)
            (error nil)))))))

(defun agent-monitor-opencode--sql-quote (str)
  "Escape STR for safe embedding in a single-quoted SQL string literal."
  (replace-regexp-in-string "'" "''" (or str "")))

;;; --- Model formatting ---

(defun agent-monitor-opencode--format-model (model-json)
  "Parse MODEL-JSON (as stored in the session.model column) into
\"providerID/id\", or nil if MODEL-JSON is absent or unparsable."
  (when (and model-json (stringp model-json) (not (string-empty-p model-json)))
    (condition-case nil
        (let* ((obj (json-parse-string model-json :object-type 'alist))
               (id (alist-get 'id obj))
               (provider (alist-get 'providerID obj)))
          (cond
           ((and provider id) (format "%s/%s" provider id))
           (id id)
           (t nil)))
      (error nil))))

;;; --- SQL NULL helper ---

(defun agent-monitor-opencode--nn (value)
  "Convert JSON null (parsed by `json-parse-string' as the symbol
`:null') to nil, so callers can use plain `or' for fallbacks.  SQL NULL
columns (e.g. session.agent, which is NULL for sessions created
without an explicit agent) would otherwise pass a non-nil `:null'
symbol through unchanged, which downstream code that expects a string
or nil can choke on."
  (unless (eq value :null) value))

;;; --- Title helpers ---

(defun agent-monitor-opencode--default-title-p (title)
  "Return non-nil if TITLE is OpenCode's placeholder for an untitled
session (e.g. \"New session - 2026-09-15T09:37:58.552Z\"), generated
before the AI has produced a real title.  OpenCode's own TUI treats
this the same way (falls back to a generic display) rather than
showing it as the session title."
  (and title (string-match-p "\\`New session\\( - .+\\)?\\'" title)))

;;; --- Session + status query ---

(defun agent-monitor-opencode--query-session (cwd)
  "Query the most recent non-archived OpenCode session for CWD.
Return an alist with session-id, name (slug), title, model, mode
\(agent), and status (idle/busy), or nil if no session is found."
  (let* ((sql (format "SELECT s.id, s.slug, s.title, s.model, s.agent,
  (SELECT json_extract(m.data,'$.role') FROM message m
     WHERE m.session_id = s.id ORDER BY m.time_created DESC LIMIT 1) AS last_role,
  (SELECT json_extract(m.data,'$.time.completed') FROM message m
     WHERE m.session_id = s.id ORDER BY m.time_created DESC LIMIT 1) AS last_completed
FROM session s
WHERE s.directory = '%s' AND s.time_archived IS NULL
ORDER BY s.time_updated DESC LIMIT 1;"
                       (agent-monitor-opencode--sql-quote cwd)))
         (rows (agent-monitor-opencode--db-query sql))
         (row (car rows)))
    (when row
      (let ((role (agent-monitor-opencode--nn (alist-get 'last_role row)))
            (completed (agent-monitor-opencode--nn (alist-get 'last_completed row)))
            (title (agent-monitor-opencode--nn (alist-get 'title row))))
        `((session-id . ,(agent-monitor-opencode--nn (alist-get 'id row)))
          (name . ,(agent-monitor-opencode--nn (alist-get 'slug row)))
          (title . ,(if (agent-monitor-opencode--default-title-p title) "" title))
          (model . ,(agent-monitor-opencode--format-model (alist-get 'model row)))
          (mode . ,(agent-monitor-opencode--nn (alist-get 'agent row)))
          (status . ,(cond
                       ((null role) "idle")
                       ((equal role "user") "busy")
                       ((and (equal role "assistant") (null completed)) "busy")
                       (t "idle"))))))))

;;; --- Last prompt / recent prompts ---

(defun agent-monitor-opencode--query-recent-prompts (session-id &optional limit)
  "Query the last LIMIT (default 1) human prompts for SESSION-ID.
Return a list of strings, most recent first."
  (when session-id
    (let* ((sql (format "SELECT json_extract(p.data,'$.text') AS text
FROM message m JOIN part p ON p.message_id = m.id
WHERE m.session_id = '%s'
  AND json_extract(m.data,'$.role') = 'user'
  AND json_extract(p.data,'$.type') = 'text'
ORDER BY m.time_created DESC, p.time_created ASC LIMIT %d;"
                         (agent-monitor-opencode--sql-quote session-id)
                         (or limit 1)))
           (rows (agent-monitor-opencode--db-query sql)))
      (delq nil (mapcar (lambda (row) (alist-get 'text row)) rows)))))

;;; --- Live status (from the agent-monitor-status plugin) ---

(defun agent-monitor-opencode--status-file (cwd pid)
  "Return the agent-monitor-status plugin's status file path for CWD and PID.
The pid is part of the filename (not just a field inside it) so that
two OpenCode processes running in the same directory at once -- e.g.
two terminals both cd'd into the same project -- each get their own
file instead of racing to overwrite one shared file.  The sanitization
here must match the plugin's `sanitize' function
\(opencode-plugin/agent-monitor-status.js) exactly, or the two sides will
look for different filenames."
  (expand-file-name
   (format "%s-%d.json" (replace-regexp-in-string "[^a-zA-Z0-9]" "-" cwd) pid)
   agent-monitor-opencode-status-dir))

(defun agent-monitor-opencode--live-status (cwd pid)
  "Return the live status ATOM (\"idle\"/\"busy\"/\"waiting\") for the
OpenCode process PID running in CWD, as last written by the
agent-monitor-status OpenCode plugin, or nil if unavailable (e.g. the
plugin isn't installed, or hasn't written anything for this process
yet).  The recorded pid inside the file is double-checked against PID
as well, purely defensively."
  (when pid
    (let ((file (agent-monitor-opencode--status-file cwd pid)))
      (when (file-readable-p file)
        (condition-case nil
            (let* ((data (json-parse-string
                          (with-temp-buffer
                            (insert-file-contents file)
                            (buffer-string))
                          :object-type 'alist))
                   (file-pid (alist-get 'pid data))
                   (status (alist-get 'status data)))
              (when (and status file-pid (= file-pid pid))
                status))
          (error nil))))))

;;; --- Enrich cache ---

(defvar agent-monitor-opencode--enrich-cache (make-hash-table :test 'equal)
  "Cache keyed by cwd.
Values: (mtime session-id name title model mode status last-prompt).")

(defun agent-monitor-opencode--newest-mtime ()
  "Return the newest mtime among the OpenCode database files."
  (let (newest)
    (dolist (suffix '("" "-wal" "-shm"))
      (let ((f (concat agent-monitor-opencode-db-path suffix)))
        (when (file-exists-p f)
          (let ((mt (file-attribute-modification-time (file-attributes f))))
            (when (or (not newest) (time-less-p newest mt))
              (setq newest mt))))))
    newest))

;;; --- Provider interface ---

(defun agent-monitor-opencode-enrich (session)
  "Enrich SESSION with title, model, mode, status, and last-prompt
from OpenCode's SQLite database, then overlay live busy/idle/asking
status from the agent-monitor-status OpenCode plugin, if installed and
running for this session (see `agent-monitor-opencode-install-plugin')."
  (let* ((cwd (agent-monitor-session-cwd session))
         (mtime (agent-monitor-opencode--newest-mtime))
         (cached (gethash cwd agent-monitor-opencode--enrich-cache)))
    (if (and cached mtime (equal (car cached) mtime))
        (let ((data (cdr cached)))
          (setf (agent-monitor-session-session-id session) (nth 0 data))
          (setf (agent-monitor-session-name session) (nth 1 data))
          (setf (agent-monitor-session-title session) (nth 2 data))
          (setf (agent-monitor-session-model session) (nth 3 data))
          (setf (agent-monitor-session-mode session) (nth 4 data))
          (setf (agent-monitor-session-status session) (nth 5 data))
          (setf (agent-monitor-session-last-prompt session) (nth 6 data)))
      (let ((info (and cwd (agent-monitor-opencode--query-session cwd))))
        (if info
            (let* ((sid (alist-get 'session-id info))
                   (name (or (alist-get 'name info) ""))
                   (title (or (alist-get 'title info) ""))
                   (model (or (alist-get 'model info) ""))
                   (mode (or (alist-get 'mode info) ""))
                   (status (or (alist-get 'status info) "unknown"))
                   (last-prompt (or (car (agent-monitor-opencode--query-recent-prompts sid 1))
                                    "")))
              (setf (agent-monitor-session-session-id session) sid)
              (setf (agent-monitor-session-name session) name)
              (setf (agent-monitor-session-title session) title)
              (setf (agent-monitor-session-model session) model)
              (setf (agent-monitor-session-mode session) mode)
              (setf (agent-monitor-session-status session) status)
              (setf (agent-monitor-session-last-prompt session) last-prompt)
              (puthash cwd
                       (cons mtime (list sid name title model mode status last-prompt))
                       agent-monitor-opencode--enrich-cache))
          (setf (agent-monitor-session-last-prompt session) "(not available)"))))
    ;; The plugin's status file is cheap to read and can change (e.g. a
    ;; permission request opening or closing) without the database
    ;; mtime changing in lockstep, so this check always runs fresh,
    ;; independent of the cache branch above.
    (let ((live-status (agent-monitor-opencode--live-status
                        cwd (agent-monitor-session-pid session))))
      (when live-status
        (setf (agent-monitor-session-status session) live-status)))))

(defun agent-monitor-opencode-detail (session)
  "Return a detailed string for SESSION with recent prompts."
  (let* ((sid (agent-monitor-session-session-id session))
         (prompts (when sid (agent-monitor-opencode--query-recent-prompts sid 10))))
    (with-temp-buffer
      (insert (format "Session: %s\n" (or (agent-monitor-session-name session) "opencode")))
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
 '(:name "opencode"
   :get-sessions-async agent-monitor-opencode--get-sessions-async
   :enrich agent-monitor-opencode-enrich
   :detail agent-monitor-opencode-detail))

(provide 'agent-monitor-opencode)
;;; agent-monitor-opencode.el ends here
