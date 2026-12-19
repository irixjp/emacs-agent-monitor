;;; agent-monitor-claude.el --- Claude Code sessions for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Fills in a Claude Code session found in a vterm buffer.  The
;; session id, working directory, and name come from
;; sessions/<pid>.json, which Claude writes at startup in its config
;; directory.  Title, model, last prompt, and last reply come from the
;; JSONL transcript, which Claude creates with the first prompt, and so
;; do the tokens in the context window.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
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
or providers).  agent-monitor looks for each running Claude's
sessions/<pid>.json and its transcript in every directory listed.

If you only ever use the default `~/.claude' directory (or a
single `CLAUDE_CONFIG_DIR'), leave this at its default.  If you
use several, list them all, e.g.:

  (setq agent-monitor-claude-config-dirs
        (list \"~/.claude_work\" \"~/.claude_personal\"))"
  :type '(repeat directory)
  :group 'agent-monitor)

;;; --- Session file ---

(defun agent-monitor-claude--read-session-file (pid)
  "Return the alist in sessions/PID.json of a configured directory, or nil.
Claude writes the file at startup and keeps its sessionId current
across /clear."
  (cl-some
   (lambda (dir)
     (let ((file (expand-file-name
                  (format "sessions/%d.json" pid) (expand-file-name dir))))
       (when (file-readable-p file)
         (condition-case nil
             (let ((obj (json-parse-string
                         (with-temp-buffer
                           (insert-file-contents file)
                           (buffer-string))
                         :object-type 'alist :null-object nil)))
               (and (equal (alist-get 'pid obj) pid) obj))
           (error nil)))))
   (or agent-monitor-claude-config-dirs (list agent-monitor-claude--dir))))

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

(defun agent-monitor-claude--context-used (msg)
  "Return the tokens in the context window that assistant MSG's usage reports.
That is the input of its request: new, cache-written, and cache-read
tokens.  Return nil when MSG has no usage or it is all zero."
  (let* ((usage (alist-get 'usage msg))
         (used (and usage
                    (apply #'+ (mapcar (lambda (key)
                                         (let ((n (alist-get key usage)))
                                           (if (numberp n) n 0)))
                                       '(input_tokens
                                         cache_creation_input_tokens
                                         cache_read_input_tokens))))))
    (and used (> used 0) used)))

(defconst agent-monitor-claude--turn-end-reasons
  '("end_turn" "stop_sequence" "max_tokens" "refusal")
  "Stop reasons of an assistant message after which Claude waits for the user.")

(defconst agent-monitor-claude--local-record-re
  "\\`<\\(?:command-name\\|local-command-\\|bash-\\)"
  "Matches the text of a user record that a local command wrote.
Such a command (as /clear or /model, or a shell command run with !)
does not start a turn.  A slash command that sends a prompt, such as a
skill, starts with <command-message> instead.")

(defun agent-monitor-claude--turn-state (entries)
  "Guess from transcript ENTRIES whether Claude works or waits.
The newest user or assistant message tells; subagent and meta messages
are skipped.  Return \"idle\" when it is an assistant message that
ended its turn, the note that the user interrupted the turn, a local
command's record, or the summary after compaction; \"busy\" for any
other; nil when ENTRIES has none.  A question Claude asks, waiting for
permission or an answer, reads as \"busy\": it ends no turn."
  (let ((state nil)
        (rest (reverse entries)))
    (while (and rest (not state))
      (let* ((entry (car rest))
             (type (alist-get 'type entry)))
        (when (and (member type '("user" "assistant"))
                   (not (eq (alist-get 'isSidechain entry) t))
                   (not (eq (alist-get 'isMeta entry) t)))
          (let ((msg (alist-get 'message entry)))
            (setq state
                  (if (equal type "assistant")
                      (if (member (alist-get 'stop_reason msg)
                                  agent-monitor-claude--turn-end-reasons)
                          "idle"
                        "busy")
                    (let ((text (agent-monitor-claude--extract-text
                                 (alist-get 'content msg))))
                      (if (or (eq (alist-get 'isCompactSummary entry) t)
                              (string-prefix-p "[Request interrupted by user" text)
                              (string-match-p agent-monitor-claude--local-record-re text))
                          "idle"
                        "busy")))))))
      (setq rest (cdr rest)))
    state))

(defun agent-monitor-claude--extract-summary (entries)
  "Extract title, last-prompt, model, last reply, and context from ENTRIES.
The last reply is the text of the newest assistant message that ended
its turn (`end_turn'), i.e. what the agent finally said.  The context
is the tokens the newest main (not subagent) assistant message used.
The turn state is guessed by `agent-monitor-claude--turn-state'."
  (let (title last-prompt last-human-prompt model reply used)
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
            (unless (or used (eq (alist-get 'isSidechain entry) t))
              (setq used (agent-monitor-claude--context-used msg)))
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
      (last-reply . ,reply)
      (context-used . ,used)
      (turn-state . ,(agent-monitor-claude--turn-state entries)))))

;;; --- Reply history ---

(defun agent-monitor-claude--answers-text (result)
  "Return the answers in RESULT, an AskUserQuestion tool result, as text.
Each question is a line, its answer after an arrow; nil if none."
  (let ((answers (and (listp result) (alist-get 'answers result))))
    (and (consp answers)
         (mapconcat (lambda (qa)
                      (format "%s → %s"
                              (if (symbolp (car qa)) (symbol-name (car qa)) (car qa))
                              (cdr qa)))
                    answers "\n"))))

(defun agent-monitor-claude--questions-text (entry)
  "Return the questions of ENTRY, an AskUserQuestion call, one per line."
  (let (questions)
    (seq-doseq (block (alist-get 'content (alist-get 'message entry)))
      (when (equal (alist-get 'name block) "AskUserQuestion")
        (seq-doseq (q (alist-get 'questions (alist-get 'input block)))
          (let ((text (alist-get 'question q)))
            (when (stringp text)
              (push text questions))))))
    (mapconcat #'identity (nreverse questions) "\n")))

(defun agent-monitor-claude--history-event (line)
  "Return the event of transcript LINE for the reply history, or nil.
The events are those of `agent-monitor-data-make-history':
- (reply . TEXT): an assistant message that ended its turn, as in the
  last reply on the card;
- (prompt . TEXT): a user message that is not a tool result or a meta
  message, or the user's answers to AskUserQuestion;
- (text . TEXT): other assistant text;
- (ask . TEXT): an AskUserQuestion call, TEXT being its questions;
- (tool): another tool call or result;
- (end): the note that the user interrupted the turn;
- (cancel): the output of a local command such as /model, which takes
  back the command line before it as a prompt.
Subagent (sidechain) messages are skipped.  Lines are parsed only when
a quick look says they may hold text."
  (let ((kind (cond
               ((string-match-p "\"isSidechain\":true" line) nil)
               ((string-match-p "\"type\":\"assistant\"" line)
                (cond
                 ((string-match-p "\"stop_reason\":\"end_turn\"" line) 'reply)
                 ((string-match-p "\"name\":\"AskUserQuestion\"" line) 'ask)
                 ((string-match-p "\"type\":\"tool_use\"" line) 'tool)
                 ((string-match-p "\"type\":\"text\"" line) 'text)))
               ((string-match-p "\"type\":\"user\"" line)
                (cond
                 ((string-match-p "\"answers\":{" line) 'answer)
                 ((string-match-p "\"toolUseResult\"\\|\"tool_result\"" line) 'tool)
                 ((not (string-match-p "\"isMeta\":true" line)) 'prompt))))))
    (if (eq kind 'tool)
        (list 'tool)
      (when kind
        (let* ((entry (condition-case nil
                          (json-parse-string line :object-type 'alist :null-object nil)
                        (error nil)))
               (type (alist-get 'type entry))
               (text (cond
                      ((not (equal type (if (memq kind '(prompt answer)) "user" "assistant")))
                       nil)
                      ((eq kind 'answer)
                       (agent-monitor-claude--answers-text
                        (alist-get 'toolUseResult entry)))
                      ((eq kind 'ask)
                       (agent-monitor-claude--questions-text entry))
                      (t (string-trim (agent-monitor-claude--extract-text
                                       (alist-get 'content (alist-get 'message entry))))))))
          (when text
            (setq text (agent-monitor-data-stamp-time
                        text (alist-get 'timestamp entry))))
          (cond
           ((eq kind 'ask) (cons 'ask (or text "")))
           ((and (eq kind 'prompt) text
                 (string-prefix-p "[Request interrupted by user" text))
            (list 'end))
           ((and (eq kind 'prompt) text
                 (string-prefix-p "<local-command-stdout>" text))
            (list 'cancel))
           ((and text (not (string-empty-p text)))
            (cons (if (eq kind 'answer) 'prompt kind) text))
           ((eq kind 'answer) (list 'tool))))))))

(defun agent-monitor-claude-history (session)
  "Return the reply history of SESSION's transcript, or nil."
  (let* ((cwd (agent-monitor-session-cwd session))
         (sid (agent-monitor-session-session-id session))
         (file (and cwd sid (agent-monitor-claude--transcript-path cwd sid))))
    (when (and file (file-readable-p file))
      (agent-monitor-data-make-history file #'agent-monitor-claude--history-event))))

;;; --- Enrich ---

(defvar agent-monitor-claude--enrich-cache (make-hash-table :test 'equal)
  "Cache keyed by session-id.
Values: (mtime title last-prompt model reply context-used turn-state).")

(defun agent-monitor-claude--transcript-data (session)
  "Return what SESSION's transcript says, or nil when there is none.
The value is the list (TITLE LAST-PROMPT MODEL REPLY CONTEXT-USED
TURN-STATE).  The transcript is parsed again only when its modification
time changed."
  (let* ((cwd (agent-monitor-session-cwd session))
         (sid (agent-monitor-session-session-id session))
         (file (and cwd sid (agent-monitor-claude--transcript-path cwd sid))))
    (when (and file (file-readable-p file))
      (let ((mtime (file-attribute-modification-time (file-attributes file)))
            (cached (gethash sid agent-monitor-claude--enrich-cache)))
        (if (and cached (equal (car cached) mtime))
            (cdr cached)
          (let* ((summary (agent-monitor-claude--extract-summary
                           (agent-monitor-claude--read-tail-expanding file)))
                 (data (list (or (alist-get 'title summary) "")
                             (or (alist-get 'last-prompt summary) "")
                             (or (alist-get 'model summary) "")
                             (alist-get 'last-reply summary)
                             (alist-get 'context-used summary)
                             (alist-get 'turn-state summary))))
            (puthash sid (cons mtime data) agent-monitor-claude--enrich-cache)
            data))))))

(defun agent-monitor-claude-enrich (session)
  "Fill in SESSION from its session file and transcript.
The transcript is parsed again only when its modification time changed."
  (let ((info (agent-monitor-claude--read-session-file
               (agent-monitor-session-pid session))))
    (when info
      (setf (agent-monitor-session-session-id session) (alist-get 'sessionId info)
            (agent-monitor-session-name session) (or (alist-get 'name info) ""))
      (let ((cwd (alist-get 'cwd info)))
        (when (and (stringp cwd) (not (string-empty-p cwd)))
          (setf (agent-monitor-session-cwd session) cwd)))))
  (let ((data (agent-monitor-claude--transcript-data session)))
    (setf (agent-monitor-session-estimated session) (nth 5 data))
    (when data
      (setf (agent-monitor-session-title session) (nth 0 data)
            (agent-monitor-session-last-prompt session) (nth 1 data)
            (agent-monitor-session-model session) (nth 2 data)
            (agent-monitor-session-last-reply session) (nth 3 data)
            (agent-monitor-session-context session) (nth 4 data)))))

(defun agent-monitor-claude-estimate-status (session)
  "Guess SESSION's status from its transcript as it is now.
Return \"idle\" or \"busy\" (see `agent-monitor-claude--turn-state'), or nil
when there is no transcript.  Its file is checked now, and parsed again
only when it changed."
  (nth 5 (agent-monitor-claude--transcript-data session)))

;;; --- Detail ---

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
         (file (and cwd sid (agent-monitor-claude--transcript-path cwd sid))))
    (if (not (and file (file-readable-p file)))
        "Transcript not found (Claude creates it with the first prompt).\n"
      (let* ((entries (agent-monitor-claude--read-tail file 32768))
             (summary (agent-monitor-claude--extract-summary entries))
             (prompts (agent-monitor-claude--extract-recent-prompts entries)))
        (with-temp-buffer
          (insert (format "Session: %s\n" (agent-monitor-session-name session)))
          (insert (format "Status:  %s\n" (agent-monitor-session-status session)))
          (insert (format "CWD:     %s\n" cwd))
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

(provide 'agent-monitor-claude)
;;; agent-monitor-claude.el ends here
