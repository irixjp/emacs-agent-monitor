;;; agent-monitor-codex.el --- Codex sessions for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Fills in a Codex session found in a vterm buffer.  Title, model,
;; and prompts come from Codex's SQLite databases, opened read-only,
;; the last reply and the context window use from the rollout file,
;; and what Codex is doing from the record hooks/codex-activity.sh
;; writes.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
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

;;; --- Thread query ---

(defvar agent-monitor-codex--enrich-cache (make-hash-table :test 'equal)
  "Cache keyed by cwd.
Values: (mtime session-id title model last-prompt rollout).")

(defun agent-monitor-codex--query-thread (cwd)
  "Find the most recent interactive Codex thread for CWD in every home.
Only `cli' threads count: `exec' runs (such as codex-request) and
subagent threads share the cwd but are not the session in the terminal.
Return an alist with session-id, title, model, first-user-message,
rollout, and home, or nil."
  (let (best best-updated)
    (dolist (home agent-monitor-codex-homes)
      (let ((out (agent-monitor-codex--sqlite
                  (agent-monitor-codex--db-file home agent-monitor-codex--state-db)
                  (format "SELECT id, COALESCE(model, ''), COALESCE(name, title), replace(replace(first_user_message, char(10), ' '), char(9), ' '), updated_at, rollout_path FROM threads WHERE cwd = %s AND archived = 0 AND source = 'cli' ORDER BY updated_at DESC LIMIT 1;"
                          (agent-monitor-codex--sql-quote cwd)))))
        (when out
          (let ((parts (split-string (car (split-string out "\n")) "\t")))
            (when (>= (length parts) 6)
              (let ((updated (string-to-number (nth 4 parts))))
                (when (or (null best-updated) (> updated best-updated))
                  (setq best-updated updated
                        best `((session-id . ,(nth 0 parts))
                               (model . ,(nth 1 parts))
                               (title . ,(nth 2 parts))
                               (first-user-message . ,(nth 3 parts))
                               (rollout . ,(nth 5 parts))
                               (home . ,home))))))))))
    (when best
      (puthash (alist-get 'session-id best) (alist-get 'home best)
               agent-monitor-codex--thread-homes))
    best))

;;; --- Last reply from the rollout file ---

(defconst agent-monitor-codex--rollout-tail-bytes 262144
  "How much of a rollout file's end to scan for the last finished turn.")

(defun agent-monitor-codex--find-backward (type fn)
  "Return FN's first non-nil value on an event of TYPE, newest first.
Search the current buffer backward from its end for lines with an
event payload of TYPE, and call FN with each payload."
  (goto-char (point-max))
  (let (value)
    (while (and (not value)
                (search-backward (format "\"%s\"" type) nil t))
      (let ((line (buffer-substring-no-properties
                   (line-beginning-position) (line-end-position))))
        (setq value
              (condition-case nil
                  (let ((payload (alist-get 'payload
                                            (json-parse-string
                                             line :object-type 'alist
                                             :null-object nil))))
                    (and (equal (alist-get 'type payload) type)
                         (funcall fn payload)))
                (error nil)))
        (beginning-of-line)))
    value))

(defun agent-monitor-codex--read-rollout (rollout)
  "Return (REPLY . CONTEXT) from the end of ROLLOUT, or nil if unreadable.
REPLY is the last agent message of the newest finished turn: Codex
writes a `task_complete' event carrying `last_agent_message' when a
turn ends.  CONTEXT is the tokens of the last request, from the newest
`token_count' event."
  (when (and (stringp rollout) (file-readable-p rollout))
    (with-temp-buffer
      (let* ((size (file-attribute-size (file-attributes rollout)))
             (beg (max 0 (- size agent-monitor-codex--rollout-tail-bytes))))
        (insert-file-contents-literally rollout nil beg size)
        (decode-coding-region (point-min) (point-max) 'utf-8)
        (cons
         (agent-monitor-codex--find-backward
          "task_complete"
          (lambda (payload)
            (let ((msg (alist-get 'last_agent_message payload)))
              (and (stringp msg)
                   (not (string-empty-p (string-trim msg)))
                   (string-trim msg)))))
         (agent-monitor-codex--find-backward
          "token_count"
          (lambda (payload)
            (let ((used (alist-get 'total_tokens
                                   (alist-get 'last_token_usage
                                              (alist-get 'info payload)))))
              (and (numberp used) (> used 0) used)))))))))

(defun agent-monitor-codex--read-last-reply (rollout)
  "Return the last agent message of the newest finished turn in ROLLOUT.
Return nil when ROLLOUT is unreadable or has none."
  (car (agent-monitor-codex--read-rollout rollout)))

;;; --- Reply history ---

(defun agent-monitor-codex--user-text (payload)
  "Return what the user typed in the user message PAYLOAD, or nil.
Codex also records text it adds itself as user messages: the
AGENTS.md instructions and tagged blocks such as <environment_context>.
Those are left out."
  (let ((texts nil))
    (mapc (lambda (content)
            (let ((text (alist-get 'text content)))
              (when (and (equal (alist-get 'type content) "input_text")
                         (stringp text)
                         (not (string-prefix-p "<" (string-trim-left text)))
                         (not (string-prefix-p "# AGENTS.md" (string-trim-left text))))
                (push text texts))))
          (alist-get 'content payload))
    (and texts (mapconcat #'identity (nreverse texts) "\n"))))

(defun agent-monitor-codex--agent-text (payload)
  "Return the text of PAYLOAD, an agent message item, or nil."
  (let (texts)
    (mapc (lambda (content)
            (let ((text (alist-get 'text content)))
              (when (and (equal (alist-get 'type content) "output_text")
                         (stringp text))
                (push text texts))))
          (alist-get 'content payload))
    (and texts (mapconcat #'identity (nreverse texts) "\n"))))

(defun agent-monitor-codex--history-event (line)
  "Return the event of rollout LINE for the reply history, or nil.
The events are those of `agent-monitor-data-make-history':
- (reply . TEXT): the last agent message of a finished turn
  (`task_complete'), as in the last reply on the card;
- (prompt . TEXT): a `user_message' event, or, in Codex versions that
  write none, a user message item;
- (text . TEXT): an agent message item, written as the turn goes on;
- (end): a turn the user interrupted (`turn_aborted')."
  (let ((kind (cond ((string-match-p "\"task_complete\"" line) 'reply)
                    ((string-match-p "\"turn_aborted\"" line) 'end)
                    ((or (string-match-p "\"user_message\"" line)
                         (string-match-p "\"role\":\"user\"" line))
                     'prompt)
                    ((string-match-p "\"role\":\"assistant\"" line) 'text))))
    (if (eq kind 'end)
        (and (string-match-p "\"payload\":{\"type\":\"turn_aborted\"" line)
             (list 'end))
      (when kind
        (let* ((obj (condition-case nil
                        (json-parse-string line :object-type 'alist :null-object nil)
                      (error nil)))
               (type (alist-get 'type obj))
               (payload (alist-get 'payload obj))
               (ptype (alist-get 'type payload))
               (text (cond
                      ((eq kind 'reply)
                       (and (equal type "event_msg")
                            (equal ptype "task_complete")
                            (alist-get 'last_agent_message payload)))
                      ((and (equal type "event_msg") (equal ptype "user_message"))
                       (alist-get 'message payload))
                      ((not (and (equal type "response_item") (equal ptype "message")))
                       nil)
                      ((eq kind 'text)
                       (and (equal (alist-get 'role payload) "assistant")
                            (agent-monitor-codex--agent-text payload)))
                      ((equal (alist-get 'role payload) "user")
                       (agent-monitor-codex--user-text payload)))))
          (and (stringp text)
               (not (string-empty-p (string-trim text)))
               (cons kind (agent-monitor-data-stamp-time
                           (string-trim text) (alist-get 'timestamp obj)))))))))

(defun agent-monitor-codex-history (session)
  "Return the reply history of SESSION's rollout file, or nil.
The rollout is the one of the thread the card shows."
  (let* ((cwd (agent-monitor-session-cwd session))
         (cached (and cwd (gethash cwd agent-monitor-codex--enrich-cache)))
         (rollout (nth 4 (cdr cached))))
    (when (and (stringp rollout) (file-readable-p rollout))
      (agent-monitor-data-make-history rollout #'agent-monitor-codex--history-event))))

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
  "Fill in SESSION from the newest interactive Codex thread in its cwd.
The databases are queried again only when one of them changed."
  (let* ((cwd (agent-monitor-session-cwd session))
         (mtime (agent-monitor-codex--newest-mtime))
         (cached (and cwd (gethash cwd agent-monitor-codex--enrich-cache)))
         (data (cond
                ((null cwd) nil)
                ((and cached mtime (equal (car cached) mtime)) (cdr cached))
                (t
                 (let ((info (agent-monitor-codex--query-thread cwd)))
                   (when info
                     (let* ((sid (alist-get 'session-id info))
                            (data (list sid
                                        (or (alist-get 'title info) "")
                                        (or (alist-get 'model info) "")
                                        (or (agent-monitor-codex--query-last-prompt sid)
                                            (alist-get 'first-user-message info)
                                            "")
                                        (alist-get 'rollout info))))
                       (puthash cwd (cons mtime data) agent-monitor-codex--enrich-cache)
                       data)))))))
    (when data
      ;; Read on every enrich: the rollout changes without the DB mtime.
      (let ((rollout (agent-monitor-codex--read-rollout (nth 4 data))))
        (setf (agent-monitor-session-session-id session) (nth 0 data)
              (agent-monitor-session-title session) (nth 1 data)
              (agent-monitor-session-model session) (nth 2 data)
              (agent-monitor-session-last-prompt session) (nth 3 data)
              (agent-monitor-session-last-reply session) (car rollout)
              (agent-monitor-session-context session) (cdr rollout))))))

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
      (insert (format "Session: %s\n" (or sid "N/A")))
      (insert (format "Status:  %s\n" (or (agent-monitor-session-status session) "unknown")))
      (insert (format "CWD:     %s\n" (or (agent-monitor-session-cwd session) "N/A")))
      (insert (format "Title:   %s\n" (or (agent-monitor-session-title session) "N/A")))
      (insert (format "Model:   %s\n" (or (agent-monitor-session-model session) "N/A")))
      (insert (format "PID:     %d\n" (agent-monitor-session-pid session)))
      (insert "\n--- Recent Prompts ---\n\n")
      (if prompts
          (dolist (p (nreverse prompts))
            (insert (format ">> %s\n\n"
                            (truncate-string-to-width p 200 nil nil "..."))))
        (insert "(no prompts found)\n"))
      (buffer-string))))

(provide 'agent-monitor-codex)
;;; agent-monitor-codex.el ends here
