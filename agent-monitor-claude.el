;;; agent-monitor-claude.el --- Claude Code provider for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Implements the Claude Code provider: async session discovery via
;; `claude agents --json' and sessions/<pid>.json (the latter covers
;; `disableAgentView').  Status for file-discovered sessions comes
;; from session-state/<session-id> written by the state.sh hook.
;; JSONL transcripts supply title, model, and last prompt.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'agent-monitor-data)

(defvar agent-monitor-claude--dir
  (or (getenv "CLAUDE_CONFIG_DIR")
      (expand-file-name ".claude" (getenv "HOME")))
  "Legacy single Claude config directory.
Superseded by `agent-monitor-claude-config-dirs'; kept as its default value.")

(defcustom agent-monitor-claude-config-dirs
  (list agent-monitor-claude--dir)
  "List of Claude Code config directories to query.

Each entry corresponds to a value that could be passed via the
`CLAUDE_CONFIG_DIR' environment variable when launching `claude'
\(for example via separate shell aliases for different accounts
or providers).  agent-monitor runs `claude agents --json' once per
directory and merges the results, and looks up transcripts in
whichever directory actually contains them.

If you only ever use the default `~/.claude' directory (or a
single `CLAUDE_CONFIG_DIR'), leave this at its default.  If you
use several, list them all, e.g.:

  (setq agent-monitor-claude-config-dirs
        (list \"~/.claude_work\" \"~/.claude_personal\"))"
  :type '(repeat directory)
  :group 'agent-monitor)

;;; --- Async session discovery ---

(defun agent-monitor-claude--skip-session-p (agent)
  "Return non-nil if AGENT should not be shown.
Drops subagent/fork names and finished background sessions."
  (or
   ;; Exclude subagents/forks. Claude harness marks these with the
   ;; "⑂" glyph in session name.
   (string-match-p "⑂" (or (alist-get 'name agent) ""))
   ;; Hide finished background sessions. They can stay visible in
   ;; `claude agents --json` while their worker process still exists,
   ;; but they are no longer actionable in agent-monitor.
   (and (equal (alist-get 'kind agent) "background")
        (equal (alist-get 'state agent) "done"))))

(defun agent-monitor-claude--live-claude-p (pid)
  "Return non-nil if PID is a live process whose command is claude.
Claude rewrites its process title, so `comm' is a version string and
the original argv lives in `args'."
  (let ((attrs (and (integerp pid) (> pid 0) (process-attributes pid))))
    (when attrs
      (equal (file-name-nondirectory
              (or (car (split-string (or (alist-get 'args attrs) ""))) ""))
             "claude"))))

(defun agent-monitor-claude--map-hook-status (raw)
  "Map a state.sh status word RAW to a dashboard status, or nil."
  (cond
   ((equal raw "BUSY") "busy")
   ((equal raw "ASKING") "waiting")
   ((equal raw "IDLE") "idle")))

(defun agent-monitor-claude--read-hook-status (dir session-id)
  "Read dashboard status from DIR/session-state/SESSION-ID, or nil.
The file is one tab-separated line: status, epoch, hook event, pid, cwd.
A numeric pid that is not a live claude process means the file was left
behind after a crash, so the status is ignored."
  (when (and (stringp session-id) (not (string-empty-p session-id)))
    (let ((file (expand-file-name
                 session-id
                 (expand-file-name "session-state" (expand-file-name dir)))))
      (when (file-readable-p file)
        (with-temp-buffer
          (insert-file-contents file nil 0 4096)
          (let* ((parts (split-string
                         (buffer-substring-no-properties
                          (line-beginning-position) (line-end-position))
                         "\t"))
                 (pid (nth 3 parts)))
            (when (or (null pid) (equal pid "-") (string-empty-p pid)
                      (and (string-match-p "\\`[0-9]+\\'" pid)
                           (agent-monitor-claude--live-claude-p
                            (string-to-number pid))))
              (agent-monitor-claude--map-hook-status (car parts)))))))))

(defun agent-monitor-claude--read-session-files (dir)
  "Read live Claude sessions from DIR/sessions/<pid>.json.
Status comes from session-state/<session-id> when that hook file is
present and its pid is still live; otherwise \"running\"."
  (let ((sessions-dir (expand-file-name "sessions" (expand-file-name dir)))
        result)
    (when (file-directory-p sessions-dir)
      (dolist (file (directory-files sessions-dir t "\\`[0-9]+\\.json\\'"))
        (condition-case nil
            (let* ((obj (json-parse-string
                         (with-temp-buffer
                           (insert-file-contents file)
                           (buffer-string))
                         :object-type 'alist))
                   (pid (alist-get 'pid obj)))
              (when (and (integerp pid)
                         (agent-monitor-claude--live-claude-p pid)
                         (not (agent-monitor-claude--skip-session-p obj)))
                (let ((hook (agent-monitor-claude--read-hook-status
                             dir (alist-get 'sessionId obj))))
                  (setf (alist-get 'status obj) (or hook "running"))
                  (when hook
                    (setf (alist-get 'statusSource obj) "hook")))
                (push obj result)))
          (error nil))))
    (nreverse result)))

(defun agent-monitor-claude--parse-agents-output (proc)
  "Parse `claude agents --json' output from PROC, or nil on failure."
  (when (and (zerop (process-exit-status proc))
             (buffer-live-p (process-buffer proc)))
    (with-current-buffer (process-buffer proc)
      (goto-char (point-min))
      (condition-case nil
          (let* ((r (json-parse-buffer :object-type 'alist))
                 (lst (if (vectorp r) (append r nil) r)))
            (mapcar (lambda (a) (cons '(statusSource . "agents") a))
                    (cl-remove-if #'agent-monitor-claude--skip-session-p lst)))
        (error nil)))))

(defun agent-monitor-claude--merge-sessions (agents files)
  "Append FILES not already present in AGENTS, matched by sessionId.
AGENTS wins so a live waiting status is not replaced by a file record."
  (let ((ids (mapcar (lambda (a) (alist-get 'sessionId a)) agents)))
    (append agents
            (cl-remove-if
             (lambda (a) (member (alist-get 'sessionId a) ids))
             files))))

(defun agent-monitor-claude--get-sessions-one (dir callback)
  "Discover Claude sessions for config DIR and call CALLBACK with alists.
Runs `claude agents --json' and also reads sessions/<pid>.json so
discovery still works when Agent View is disabled.  Agents records
win on sessionId.  Return the process object for cancellation."
  (let* ((buf (generate-new-buffer " *agent-monitor-claude*"))
         (process-environment
          (cons (format "CLAUDE_CONFIG_DIR=%s" (expand-file-name dir))
                process-environment)))
    (make-process
     :name "agent-monitor-claude-agents"
     :buffer buf
     :command '("claude" "agents" "--json")
     :sentinel
     (lambda (proc _event)
       (when (memq (process-status proc) '(exit signal))
         (unwind-protect
             (funcall callback
                      (agent-monitor-claude--merge-sessions
                       (agent-monitor-claude--parse-agents-output proc)
                       (agent-monitor-claude--read-session-files dir)))
           (when (buffer-live-p (process-buffer proc))
             (kill-buffer (process-buffer proc)))))))))

(defun agent-monitor-claude--get-sessions-async (callback)
  "Discover Claude sessions once per `agent-monitor-claude-config-dirs'.
Merge the results and call CALLBACK with the combined list of alists.
Return a list of process objects for cancellation management."
  (let* ((dirs (or agent-monitor-claude-config-dirs (list agent-monitor-claude--dir)))
         (pending (length dirs))
         (all nil))
    (if (zerop pending)
        (progn (funcall callback nil) nil)
      (mapcar
       (lambda (dir)
         (agent-monitor-claude--get-sessions-one
          dir
          (lambda (agents)
            (setq all (append all agents))
            (cl-decf pending)
            (when (zerop pending)
              (funcall callback all)))))
       dirs))))

;;; --- Transcript helpers ---

(defun agent-monitor-claude--transcript-path (cwd session-id)
  "Derive transcript JSONL path from CWD and SESSION-ID.
Searches each directory in `agent-monitor-claude-config-dirs' and returns
the first path where the file actually exists, falling back to the
path under the first configured directory if none match."
  (let* ((escaped (replace-regexp-in-string "[^[:alnum:]]" "-" cwd))
         (dirs (or agent-monitor-claude-config-dirs (list agent-monitor-claude--dir)))
         (candidates
          (mapcar (lambda (dir)
                    (expand-file-name (concat session-id ".jsonl")
                                      (expand-file-name escaped
                                                        (expand-file-name "projects"
                                                                          (expand-file-name dir)))))
                  dirs)))
    (or (cl-find-if #'file-readable-p candidates)
        (car candidates))))

(defun agent-monitor-claude--read-tail (file &optional bytes)
  "Read the last BYTES (default 16384) of FILE as parsed JSON lines.
Only parses lines relevant to lightweight extraction: ai-title,
last-prompt, small user messages, and small assistant messages (for model)."
  (let ((bytes (or bytes 16384)))
    (when (file-readable-p file)
      (let* ((attrs (file-attributes file))
             (size (file-attribute-size attrs))
             (start (max 0 (- size bytes))))
        (with-temp-buffer
          (insert-file-contents file nil start size)
          (goto-char (point-min))
          (when (> start 0)
            (forward-line 1))
          (let (result)
            (while (not (eobp))
              (let* ((beg (line-beginning-position))
                     (end (line-end-position))
                     (len (- end beg))
                     relevant)
                (when (> len 0)
                  (save-excursion
                    (goto-char beg)
                    (setq relevant
                          (or (search-forward "\"ai-title\"" end t)
                              (progn (goto-char beg)
                                     (search-forward "\"last-prompt\"" end t))
                              (and (progn (goto-char beg)
                                         (search-forward "\"type\":\"user\"" end t))
                                   (< len 32768))
                              ;; Larger cap: a long final reply is one line.
                              (and (progn (goto-char beg)
                                         (search-forward "\"type\":\"assistant\"" end t))
                                   (< len 262144)))))
                  (when relevant
                    (let ((line (buffer-substring-no-properties beg end)))
                      (condition-case nil
                          (push (json-parse-string line :object-type 'alist) result)
                        (error nil)))))
)
              (forward-line 1))
            (nreverse result)))))))

(defconst agent-monitor-claude--tail-growth-factor 4
  "Multiplier applied to the tail window each retry in
`agent-monitor-claude--read-tail-expanding' when the title is not found.")

(defconst agent-monitor-claude--tail-max-attempts 4
  "Maximum number of window expansions in
`agent-monitor-claude--read-tail-expanding' (16K -> 64K -> 256K -> 1M).")

(defun agent-monitor-claude--read-tail-expanding (file)
  "Read tail entries from FILE, growing the window backward when the
title or the last reply is not found in the initial (lightweight) window.

A single busy conversation turn can push the most recent ai-title
past a small fixed-size tail window (see `agent-monitor-claude--read-tail'),
which would otherwise make the title look empty until the next
unrelated transcript change shifts the window.  The last reply needs
the same: a large attachment entry written right after it can push it
out of the window.  Retrying with a
larger window is bounded by `agent-monitor-claude--tail-max-attempts' so a
transcript that genuinely has no title yet does not get re-read in
full on every enrich cycle."
  (let ((bytes 16384)
        (attempts 0)
        (size (and (file-readable-p file)
                   (file-attribute-size (file-attributes file))))
        entries)
    (while (progn
             (setq entries (agent-monitor-claude--read-tail file bytes))
             (and (let ((summary (agent-monitor-claude--extract-summary entries)))
                    (not (and (alist-get 'title summary)
                              (alist-get 'last-reply summary))))
                  (< attempts agent-monitor-claude--tail-max-attempts)
                  (< bytes (or size 0))))
      (setq bytes (* bytes agent-monitor-claude--tail-growth-factor))
      (cl-incf attempts))
    entries))

(defun agent-monitor-claude--extract-text (content)
  "Extract text from a message CONTENT field (string or content-block array)."
  (cond
   ((stringp content) content)
   ((vectorp content)
    (let (texts)
      (seq-doseq (block content)
        (when (equal (alist-get 'type block) "text")
          (push (alist-get 'text block) texts)))
      (mapconcat #'identity (nreverse texts) "\n")))
   (t "")))

(defun agent-monitor-claude--extract-summary (entries)
  "Extract title, last-prompt, model, and last reply from ENTRIES.
The last reply is the text of the newest assistant message that ended
its turn (`end_turn'), i.e. what the agent finally said."
  (let (title last-prompt last-human-prompt model reply)
    (dolist (entry (reverse entries))
      (let ((type (alist-get 'type entry)))
        (cond
         ((and (not title) (equal type "ai-title"))
          (setq title (alist-get 'aiTitle entry)))
         ((and (not last-prompt) (equal type "last-prompt"))
          (setq last-prompt (alist-get 'lastPrompt entry)))
         ((equal type "assistant")
          (let ((msg (alist-get 'message entry)))
            (unless model
              (setq model (alist-get 'model msg)))
            (when (and (not reply)
                       (equal (alist-get 'stop_reason msg) "end_turn"))
              (let ((text (string-trim (agent-monitor-claude--extract-text
                                        (alist-get 'content msg)))))
                (unless (string-empty-p text)
                  (setq reply text))))))
         ((and (not last-human-prompt) (equal type "user")
               (not (alist-get 'toolUseResult entry)))
          (let* ((msg (alist-get 'message entry))
                 (content (alist-get 'content msg))
                 (text (agent-monitor-claude--extract-text content)))
            (unless (string-empty-p text)
              (setq last-human-prompt text)))))))
    `((title . ,title)
      (last-prompt . ,(or last-human-prompt last-prompt))
      (model . ,model)
      (last-reply . ,reply))))

(defun agent-monitor-claude--read-permission-mode (file)
  "Read the last permission-mode value from FILE.
Scans backwards from end in 64KB chunks to find the last
type:permission-mode entry without reading the whole file."
  (when (file-readable-p file)
    (let* ((size (file-attribute-size (file-attributes file)))
           (chunk 65536)
           (pos size)
           result)
      (while (and (not result) (> pos 0))
        (let* ((start (max 0 (- pos chunk)))
               (end pos))
          (with-temp-buffer
            (insert-file-contents file nil start end)
            (goto-char (point-max))
            (when (search-backward "\"type\":\"permission-mode\"" nil t)
              (beginning-of-line)
              (let ((line (buffer-substring-no-properties
                           (point) (line-end-position))))
                (condition-case nil
                    (let ((obj (json-parse-string line :object-type 'alist)))
                      (setq result (alist-get 'permissionMode obj)))
                  (error nil))))))
        (setq pos (max 0 (- pos chunk))))
      result)))

;;; --- vterm buffer fallback linking ---

(defun agent-monitor-claude--normalize-dir (dir)
  "Return DIR as an absolute, truenamed directory path with trailing slash.
If DIR is nil/empty, return nil.  Falls back to `expand-file-name' if
`file-truename' cannot be resolved (for example on missing paths)."
  (when (and (stringp dir) (not (string-empty-p dir)))
    (let* ((expanded (expand-file-name dir))
           (truename (condition-case nil
                         (file-truename expanded)
                       (error expanded))))
      (file-name-as-directory truename))))

(defun agent-monitor-claude--vterm-shell-pid (buf)
  "Return BUF's live vterm shell pid, or nil if unavailable."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (and (eq major-mode 'vterm-mode)
                 (boundp 'vterm--process)
                 vterm--process
                 (process-live-p vterm--process))
        (process-id vterm--process)))))

(defun agent-monitor-claude--find-vterm-buffer-fallback (session)
  "Best-effort vterm buffer lookup for SESSION when PID linking fails.
Daemon-managed Claude sessions can report a worker pid that is detached from
the vterm shell process tree, so `agent-monitor-data--find-vterm-buffer' cannot
resolve them by PPID chain.  This fallback tries:
1) session-name + cwd match
2) session-name match
3) cwd match
Only a unique candidate is accepted at each step."
  (let* ((session-name (agent-monitor-session-name session))
         (session-cwd (agent-monitor-claude--normalize-dir
                       (agent-monitor-session-cwd session)))
         name-matches
         cwd-matches)
    (dolist (buf (buffer-list))
      (let ((shell-pid (agent-monitor-claude--vterm-shell-pid buf)))
        (when shell-pid
          (with-current-buffer buf
            (let ((buf-name (buffer-name buf))
                  (buf-cwd (agent-monitor-claude--normalize-dir default-directory)))
              (when (and (stringp session-name)
                         (not (string-empty-p session-name))
                         (string-match-p (regexp-quote session-name) buf-name))
                (push buf name-matches))
              (when (and session-cwd buf-cwd (equal session-cwd buf-cwd))
                (push buf cwd-matches)))))))
    (let ((name+cwd (cl-intersection name-matches cwd-matches :test #'eq)))
      (cond
       ((= (length name+cwd) 1) (car name+cwd))
       ((= (length name-matches) 1) (car name-matches))
       ((= (length cwd-matches) 1) (car cwd-matches))
       (t nil)))))

;;; --- Enrichment cache ---

(defvar agent-monitor-claude--enrich-cache (make-hash-table :test 'equal)
  "Cache keyed by session-id.  Values: (mtime title last-prompt model mode reply).")

;;; --- Provider interface ---

(defun agent-monitor-claude-enrich (session)
  "Enrich SESSION with title, model, and last-prompt from the transcript.
Uses file modification time to skip re-reading unchanged files."
  (let* ((cwd (agent-monitor-session-cwd session))
         (sid (agent-monitor-session-session-id session))
         (file (agent-monitor-claude--transcript-path cwd sid)))
    (when (file-readable-p file)
      (let* ((mtime (file-attribute-modification-time (file-attributes file)))
             (cached (gethash sid agent-monitor-claude--enrich-cache)))
        (if (and cached (equal (car cached) mtime))
            (let ((data (cdr cached)))
              (setf (agent-monitor-session-title session) (nth 0 data))
              (setf (agent-monitor-session-last-prompt session) (nth 1 data))
              (setf (agent-monitor-session-model session) (nth 2 data))
              (setf (agent-monitor-session-mode session) (nth 3 data))
              (setf (agent-monitor-session-last-reply session) (nth 4 data)))
          (let* ((entries (agent-monitor-claude--read-tail-expanding file))
                 (summary (agent-monitor-claude--extract-summary entries))
                 (name (or (agent-monitor-session-name session) ""))
                 (title-from-transcript (or (alist-get 'title summary) ""))
                 (title (if (and (not (string-empty-p name))
                                 ;; During permission prompts, transcript ai-title
                                 ;; can lag behind a renamed session title. Prefer
                                 ;; the authoritative session name when waiting.
                                 (equal (agent-monitor-session-status session) "waiting"))
                            name
                          title-from-transcript))
                 (prompt (or (alist-get 'last-prompt summary) ""))
                 (model (or (alist-get 'model summary) ""))
                 (mode (or (agent-monitor-claude--read-permission-mode file) ""))
                 (reply (alist-get 'last-reply summary)))
            (setf (agent-monitor-session-title session) title)
            (setf (agent-monitor-session-last-prompt session) prompt)
            (setf (agent-monitor-session-model session) model)
            (setf (agent-monitor-session-mode session) mode)
            (setf (agent-monitor-session-last-reply session) reply)
            (puthash sid (cons mtime (list title prompt model mode reply))
                     agent-monitor-claude--enrich-cache))))
      (unless (agent-monitor-session-vterm-buffer session)
        (let ((fallback (agent-monitor-claude--find-vterm-buffer-fallback session)))
          (when fallback
            (setf (agent-monitor-session-vterm-buffer session) fallback
                  (agent-monitor-session-shell-pid session)
                  (agent-monitor-claude--vterm-shell-pid fallback))))))))

(defun agent-monitor-claude--extract-recent-prompts (entries &optional limit)
  "Extract the last LIMIT (default 5) human prompts from ENTRIES."
  (let ((limit (or limit 5))
        prompts)
    (dolist (entry (reverse entries))
      (when (and (equal (alist-get 'type entry) "user")
                 (not (alist-get 'toolUseResult entry))
                 (< (length prompts) limit))
        (let* ((msg (alist-get 'message entry))
               (content (alist-get 'content msg))
               (text (agent-monitor-claude--extract-text content)))
          (unless (string-empty-p text)
            (push text prompts)))))
    (nreverse prompts)))

(defun agent-monitor-claude-detail (session)
  "Return a detailed string for SESSION with recent prompts."
  (let* ((cwd (agent-monitor-session-cwd session))
         (sid (agent-monitor-session-session-id session))
         (file (agent-monitor-claude--transcript-path cwd sid)))
    (if (not (file-readable-p file))
        "Transcript file not found."
      (let* ((entries (agent-monitor-claude--read-tail file 32768))
             (summary (agent-monitor-claude--extract-summary entries))
             (prompts (agent-monitor-claude--extract-recent-prompts entries)))
        (with-temp-buffer
          (insert (format "Session: %s\n" (agent-monitor-session-name session)))
          (insert (format "Status:  %s\n" (agent-monitor-session-status session)))
          (insert (format "CWD:     %s\n" (agent-monitor-session-cwd session)))
          (insert (format "Title:   %s\n" (or (alist-get 'title summary) "N/A")))
          (insert (format "Model:   %s\n" (or (alist-get 'model summary) "N/A")))
          (insert (format "PID:     %d\n" (agent-monitor-session-pid session)))
          (insert "\n--- Recent Prompts ---\n\n")
          (if prompts
              (dolist (p prompts)
                (insert (format ">> %s\n\n"
                                (truncate-string-to-width p 200 nil nil "..."))))
            (insert "(no prompts found)\n"))
          (buffer-string))))))

;;; --- Auto-register ---

(agent-monitor-register-provider
 '(:name "claude"
   :get-sessions-async agent-monitor-claude--get-sessions-async
   :enrich agent-monitor-claude-enrich
   :detail agent-monitor-claude-detail))

(provide 'agent-monitor-claude)
;;; agent-monitor-claude.el ends here
