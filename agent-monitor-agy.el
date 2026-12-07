;;; agent-monitor-agy.el --- Antigravity CLI (agy) sessions for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Fills in an agy session found in a vterm buffer.  The conversation
;; id and title come from conversation_summaries.db, opened read-only:
;; the newest conversation in the session's working directory that was
;; updated after this agy started.  Prompts come from history.jsonl,
;; which agy appends to for each prompt typed in its interactive mode.
;; agy keeps the model and the replies only inside protobuf blobs, so
;; they are not shown.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'agent-monitor-data)

(declare-function agent-monitor-codex--sqlite "agent-monitor-codex")

(defcustom agent-monitor-agy-dirs '("~/.gemini/antigravity-cli")
  "Directories agy keeps its conversations and history.jsonl in.
List more than one if you run agy with several data directories, in the
same way as `agent-monitor-claude-config-dirs'."
  :type '(repeat directory)
  :group 'agent-monitor)

(defconst agent-monitor-agy--summaries-db "conversation_summaries.db")
(defconst agent-monitor-agy--history-file "history.jsonl")

(defconst agent-monitor-agy--start-slack 5
  "Seconds before an agy's start that a conversation may be updated and
still count as its own, for clock rounding in the database.")

;;; --- Files ---

(defun agent-monitor-agy--file (dir name)
  "Return the path of NAME in agy data DIR."
  (expand-file-name name (expand-file-name dir)))

(defun agent-monitor-agy--stamp ()
  "Return the modification times of every file the enrich reads.
A change in any of them means the data must be read again."
  (let (stamp)
    (dolist (dir agent-monitor-agy-dirs)
      (dolist (name (list agent-monitor-agy--summaries-db
                          (concat agent-monitor-agy--summaries-db "-wal")
                          agent-monitor-agy--history-file))
        (let ((f (agent-monitor-agy--file dir name)))
          (push (and (file-exists-p f)
                     (file-attribute-modification-time (file-attributes f)))
                stamp))))
    stamp))

(defun agent-monitor-agy--uri-to-path (uri)
  "Return the local path of a file:// URI, or nil."
  (when (and (stringp uri) (string-prefix-p "file://" uri))
    (decode-coding-string (url-unhex-string (substring uri (length "file://")))
                          'utf-8)))

(defun agent-monitor-agy--same-dir-p (a b)
  "Return non-nil if directory names A and B are the same."
  (and a b (equal (directory-file-name a) (directory-file-name b))))

;;; --- Conversations ---

(defun agent-monitor-agy--conversations (dir since)
  "Return the top-level conversations of DIR updated after SINCE.
SINCE is in epoch seconds.  Each is a plist with :dir :id :title
:preview :time :input-time :cwd, newest first; :time is the last
update and :input-time the last prompt, in epoch seconds.  Subagent
conversations are left out."
  (when (fboundp 'agent-monitor-codex--sqlite)
    (let ((out (agent-monitor-codex--sqlite
                (agent-monitor-agy--file dir agent-monitor-agy--summaries-db)
                ;; strftime reads the fraction and the UTC offset agy writes.
                (format "SELECT conversation_id, replace(replace(title, char(10), ' '), char(9), ' '), replace(replace(preview, char(10), ' '), char(9), ' '), CAST(strftime('%%s', last_modified_time) AS INTEGER) AS t, json_extract(workspace_uris, '$[0]'), COALESCE(CAST(strftime('%%s', last_user_input_time) AS INTEGER), 0) FROM conversation_summaries WHERE nesting_depth = 0 AND parent_conversation_id = '' AND t >= %d ORDER BY t DESC;"
                        (floor since)))))
      (when out
        (delq nil
              (mapcar (lambda (line)
                        (let ((parts (split-string line "\t")))
                          (when (>= (length parts) 6)
                            (list :dir dir :id (nth 0 parts)
                                  :title (nth 1 parts)
                                  :preview (nth 2 parts)
                                  :time (string-to-number (nth 3 parts))
                                  :input-time (string-to-number (nth 5 parts))
                                  :cwd (agent-monitor-agy--uri-to-path (nth 4 parts))))))
                      (split-string out "\n" t)))))))

(defun agent-monitor-agy--find-conversation (cwd since)
  "Return the newest conversation in CWD updated after SINCE, or nil."
  (let (best)
    (dolist (dir agent-monitor-agy-dirs)
      (let ((conv (cl-find-if (lambda (c)
                                (agent-monitor-agy--same-dir-p (plist-get c :cwd) cwd))
                              (agent-monitor-agy--conversations dir since))))
        (when (and conv (or (null best) (> (plist-get conv :time) (plist-get best :time))))
          (setq best conv))))
    best))

;;; --- History ---

(defun agent-monitor-agy--read-history (dir)
  "Return the entries of DIR's history.jsonl, oldest first.
Each is a plist with :id :cwd :time :text :slash.  :id is nil for the
first prompt of a conversation, which agy logs before it has an id."
  (let ((file (agent-monitor-agy--file dir agent-monitor-agy--history-file))
        result)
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
                       (ts (alist-get 'timestamp obj))
                       (text (string-trim (or (alist-get 'display obj) ""))))
                  (when (numberp ts)
                    (push (list :id (alist-get 'conversationId obj)
                                :cwd (alist-get 'workspace obj)
                                :time (/ ts 1000.0)
                                :text text
                                :slash (or (equal (alist-get 'type obj) "slash_command")
                                           (string-prefix-p "/" text)))
                          result)))
              (error nil)))
          (forward-line 1))))
    (nreverse result)))

(defun agent-monitor-agy--prompts (dirs id cwd since)
  "Return the prompts of conversation ID in DIRS, most recent first.
A prompt without an id counts when it was typed in CWD after SINCE:
agy logs the first prompt of a conversation before giving it an id.
Slash commands and empty prompts are left out."
  (let (result)
    (dolist (dir dirs)
      (dolist (e (agent-monitor-agy--read-history dir))
        (when (and (not (plist-get e :slash))
                   (not (string-empty-p (plist-get e :text)))
                   (if (plist-get e :id)
                       (and id (equal (plist-get e :id) id))
                     (and (agent-monitor-agy--same-dir-p (plist-get e :cwd) cwd)
                          (>= (plist-get e :time) since))))
          (push e result))))
    (mapcar (lambda (e) (plist-get e :text))
            (sort result (lambda (a b) (> (plist-get a :time) (plist-get b :time)))))))

;;; --- Enrich ---

(defun agent-monitor-agy--process-start (pid)
  "Return the start time of process PID in epoch seconds, or nil."
  (let ((start (alist-get 'start (ignore-errors (process-attributes pid)))))
    (and start (float-time start))))

(defun agent-monitor-agy--since (session)
  "Return the time after which a conversation can belong to SESSION.
That is the start of its agy process, so a conversation from an earlier
agy in the same directory is not shown.  When the start is unknown,
every conversation counts."
  (let ((start (agent-monitor-agy--process-start (agent-monitor-session-pid session))))
    (if start (- start agent-monitor-agy--start-slack) 0)))

(defvar agent-monitor-agy--enrich-cache (make-hash-table :test 'eql)
  "Cache keyed by pid.  Values: (stamp cwd session-id title last-prompt).")

(defun agent-monitor-agy--query (session)
  "Return (SESSION-ID TITLE LAST-PROMPT) for SESSION, or nil."
  (let* ((cwd (agent-monitor-session-cwd session))
         (since (agent-monitor-agy--since session))
         (conv (agent-monitor-agy--find-conversation cwd since))
         (dirs (if conv (list (plist-get conv :dir)) agent-monitor-agy-dirs))
         (prompt (car (agent-monitor-agy--prompts dirs (plist-get conv :id) cwd since))))
    (when (or conv prompt)
      (list (plist-get conv :id)
            (or (plist-get conv :title) "")
            (or prompt (plist-get conv :preview) "")))))

(defun agent-monitor-agy-enrich (session)
  "Fill in SESSION's conversation id, title, and last prompt.
The files are read again only when one of them changed."
  (require 'agent-monitor-codex)
  (let* ((pid (agent-monitor-session-pid session))
         (cwd (agent-monitor-session-cwd session))
         (stamp (agent-monitor-agy--stamp))
         (cached (gethash pid agent-monitor-agy--enrich-cache))
         (data (cond
                ((null cwd) nil)
                ((and cached (equal (nth 0 cached) stamp) (equal (nth 1 cached) cwd))
                 (nthcdr 2 cached))
                (t
                 (let ((data (agent-monitor-agy--query session)))
                   (puthash pid (cons stamp (cons cwd data))
                            agent-monitor-agy--enrich-cache)
                   data)))))
    (when data
      (setf (agent-monitor-session-session-id session) (nth 0 data)
            (agent-monitor-session-title session) (nth 1 data)
            (agent-monitor-session-last-prompt session) (nth 2 data)))))

;;; --- Detail ---

(defun agent-monitor-agy-detail (session)
  "Return a detailed string for SESSION with recent prompts."
  (let* ((sid (agent-monitor-session-session-id session))
         (cwd (agent-monitor-session-cwd session))
         (prompts (and cwd (agent-monitor-agy--prompts
                            agent-monitor-agy-dirs sid cwd
                            (agent-monitor-agy--since session)))))
    (with-temp-buffer
      (insert (format "Session: %s\n" (or sid "N/A")))
      (insert (format "Status:  %s\n" (or (agent-monitor-session-status session) "unknown")))
      (insert (format "CWD:     %s\n" (or cwd "N/A")))
      (let ((title (agent-monitor-session-title session)))
        (insert (format "Title:   %s\n" (if (and title (not (string-empty-p title))) title "N/A"))))
      (insert "Model:   N/A (agy does not record it in a readable form)\n")
      (insert (format "PID:     %d\n" (agent-monitor-session-pid session)))
      (insert "\n--- Recent Prompts ---\n\n")
      (if prompts
          (dolist (p (reverse (seq-take prompts 10)))
            (insert (format ">> %s\n\n"
                            (truncate-string-to-width p 200 nil nil "..."))))
        (insert "(no prompts found)\n"))
      (buffer-string))))

(provide 'agent-monitor-agy)
;;; agent-monitor-agy.el ends here
