;;; agent-monitor-data.el --- Data collection for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Common data layer.  A collection lists the agents running in vterm
;; and ghostel buffers: one asynchronous `ps' finds every `claude', `codex',
;; and `agy' process whose ancestor is the shell of a live terminal buffer, and one
;; asynchronous `lsof' reads their working directories.  Each agent's
;; module then fills in title, model, prompt, and reply, and its status
;; comes from the OSC 7501 reports `agent-monitor-osc-mode' recorded in
;; that buffer.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'parse-time)
(require 'agent-monitor-osc)

(declare-function agent-monitor-claude-enrich "agent-monitor-claude")
(declare-function agent-monitor-claude-detail "agent-monitor-claude")
(declare-function agent-monitor-codex-enrich "agent-monitor-codex")
(declare-function agent-monitor-codex-detail "agent-monitor-codex")
(declare-function agent-monitor-codex-activity "agent-monitor-codex")
(declare-function agent-monitor-agy-enrich "agent-monitor-agy")
(declare-function agent-monitor-agy-detail "agent-monitor-agy")
(declare-function agent-monitor-claude-history "agent-monitor-claude")
(declare-function agent-monitor-claude-estimate-status "agent-monitor-claude")
(declare-function agent-monitor-codex-history "agent-monitor-codex")
(declare-function vterm-send-string "vterm")
(declare-function vterm-send-return "vterm")
(declare-function vterm-send-key "vterm")
(declare-function ghostel-send-string "ghostel")
(declare-function ghostel-paste-string "ghostel")
(declare-function ghostel-send-key "ghostel")
(defvar vterm--process)
(defvar ghostel--process)
(defvar ghostel--pid)

(cl-defstruct agent-monitor-session
  type
  pid
  session-id
  cwd
  name
  status
  vterm-buffer
  title
  last-prompt
  model
  ;; Filled from OSC 7501 reports (see `agent-monitor-data-apply-osc').
  activity
  blocked-kind
  ;; Percent done (0-100) while BUSY or ASKING, when the agent reports it.
  progress
  children
  state-since
  ;; Non-nil while an OSC 7501 report sets the status.
  reported
  ;; What the agent last said when it finished a turn.
  last-reply
  ;; Tokens in the context window as of the last request, or nil.
  context
  ;; Status guessed from the agent's data ("idle" or "busy"), or
  ;; nil; shown while no OSC 7501 report sets the status.
  estimated)

;;; --- Finding agents in terminal buffers ---

(defconst agent-monitor-data--agent-programs
  '(("claude" . "claude") ("codex" . "codex") ("agy" . "agy"))
  "Program name -> session type.")

(defconst agent-monitor-data--print-mode-re
  "\\(?:\\`\\|[ \t]\\)\\(?:-p\\|--print\\|--prompt\\)\\(?:[ \t=]\\|\\'\\)"
  "Matches the flags that run agy once without its terminal interface.
Such a run (for example one a Claude in vterm starts) is not a session
in the terminal.")

(defconst agent-monitor-data--max-depth 8
  "How many parents to walk up from an agent to its terminal's shell.")

(defun agent-monitor-data--terminal-pid (buffer)
  "Return the PID of the shell of terminal BUFFER, or nil.
BUFFER counts when it is a vterm or ghostel buffer whose process lives.
For ghostel the PID is that of the child it started (the shell, or
`login' when it wraps the shell), also when ghostel owns the PTY and
its process is an event pipe."
  (with-current-buffer buffer
    (cond
     ((eq major-mode 'vterm-mode)
      (and (boundp 'vterm--process)
           (processp vterm--process)
           (process-live-p vterm--process)
           (process-id vterm--process)))
     ((derived-mode-p 'ghostel-mode)
      (and (boundp 'ghostel--process)
           (processp ghostel--process)
           (process-live-p ghostel--process)
           (boundp 'ghostel--pid)
           (integerp ghostel--pid)
           ghostel--pid)))))

(defun agent-monitor-data--get-terminal-buffers ()
  "Return a hash table mapping shell-PID -> vterm or ghostel buffer."
  (let ((table (make-hash-table :test 'eql)))
    (dolist (buf (buffer-list))
      (let ((pid (agent-monitor-data--terminal-pid buf)))
        (when pid
          (puthash pid buf table))))
    table))

(defcustom agent-monitor-data-send-enter-delay 0.2
  "Seconds between a pasted prompt and the Enter that submits it.
An agent may leave a paste unsent when Enter arrives with its end.
0 sends Enter at once."
  :type 'number
  :group 'agent-monitor)

(defun agent-monitor-data--paste-safe (text)
  "Return TEXT with each ESC replaced by ␛ (U+241B).
An ESC [ 2 0 1 ~ in the text would end a bracketed paste early, and
the rest would be typed as keys."
  (replace-regexp-in-string "\e" "␛" text t t))

(defun agent-monitor-data--send-return (buffer)
  "Type Enter into terminal BUFFER, if it is still live."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (derived-mode-p 'ghostel-mode)
          (ghostel-send-key "return")
        (vterm-send-return)))))

(defun agent-monitor-data-send (buffer text &optional paste)
  "Type TEXT and then Enter into terminal BUFFER.
With PASTE non-nil TEXT is sent as a bracketed paste, so its newlines
do not submit it, and Enter follows `agent-monitor-data-send-enter-delay'
seconds later.  BUFFER is a vterm or ghostel buffer."
  (let ((text (if paste (agent-monitor-data--paste-safe text) text)))
    (with-current-buffer buffer
      (cond
       ((not (derived-mode-p 'ghostel-mode)) (vterm-send-string text paste))
       (paste (ghostel-paste-string text))
       (t (ghostel-send-string text)))))
  (if (and paste (> agent-monitor-data-send-enter-delay 0))
      (run-at-time agent-monitor-data-send-enter-delay nil
                   #'agent-monitor-data--send-return buffer)
    (agent-monitor-data--send-return buffer)))

(defun agent-monitor-data-send-escape (buffer)
  "Press Esc in terminal BUFFER."
  (with-current-buffer buffer
    (if (derived-mode-p 'ghostel-mode)
        (ghostel-send-key "escape")
      (vterm-send-key "<escape>"))))

(defun agent-monitor-data--agent-type (args)
  "Return the session type of a process whose command line is ARGS, or nil.
Claude rewrites its process title, so the program is read from the
first word of ARGS rather than from the executable.  An agy run in
print mode is not a session."
  (let* ((program (car (split-string (or args ""))))
         (type (and program
                    (cdr (assoc (file-name-nondirectory program)
                                agent-monitor-data--agent-programs)))))
    (unless (and (equal type "agy")
                 (string-match-p agent-monitor-data--print-mode-re args))
      type)))

(defun agent-monitor-data--parse-ps (output)
  "Parse `ps -A -o pid=,ppid=,args=' OUTPUT.
Return (PPIDS . AGENTS): a hash table PID -> PPID and an alist
PID -> session type of the agent processes."
  (let ((ppids (make-hash-table :test 'eql))
        agents)
    (dolist (line (split-string output "\n" t))
      (when (string-match "\\`[ \t]*\\([0-9]+\\)[ \t]+\\([0-9]+\\)[ \t]*\\(.*\\)" line)
        (let* ((pid (string-to-number (match-string 1 line)))
               (ppid (string-to-number (match-string 2 line)))
               (type (agent-monitor-data--agent-type (match-string 3 line))))
          (puthash pid ppid ppids)
          (when type
            (push (cons pid type) agents)))))
    (cons ppids (nreverse agents))))

(defun agent-monitor-data--agents-in-vterm (ppids agents vterm-table)
  "Return (PID TYPE BUFFER) for each of AGENTS that runs in a terminal.
PPIDS maps PID -> PPID; AGENTS is an alist PID -> type; VTERM-TABLE
maps shell PID -> vterm or ghostel buffer.  An agent whose ancestor is
an agent of the same type is a helper process of that agent and is
left out."
  (let (result)
    (dolist (agent agents)
      (let ((pid (car agent))
            (type (cdr agent))
            (depth 0)
            buffer nested)
        (let ((p (gethash pid ppids)))
          (while (and p (not buffer) (not nested)
                      (< depth agent-monitor-data--max-depth))
            (cond
             ((gethash p vterm-table) (setq buffer (gethash p vterm-table)))
             ((equal (cdr (assq p agents)) type) (setq nested t))
             (t (setq p (gethash p ppids))))
            (cl-incf depth)))
        (when (and buffer (not nested))
          (push (list pid type buffer) result))))
    (sort result (lambda (a b) (< (car a) (car b))))))

(defun agent-monitor-data--parse-lsof (output)
  "Parse `lsof -F pn' OUTPUT into an alist PID -> working directory."
  (let (pid result)
    (dolist (line (split-string output "\n" t))
      (pcase (aref line 0)
        (?p (setq pid (string-to-number (substring line 1))))
        (?n (when pid
              (push (cons pid (substring line 1)) result)))))
    result))

;;; --- Last window that showed an agent's terminal buffer ---

(defvar-local agent-monitor-data--last-window nil
  "Window that most recently showed this agent's terminal buffer.")

(defun agent-monitor-data--on-window-buffer (window)
  "Remember WINDOW if it shows the current buffer.
Run buffer-locally from `window-buffer-change-functions', which also
calls it for windows the buffer was just removed from; skip those.
Skip it too while the minibuffer is active: there the buffer is only
previewed (as `consult-buffer' does), and the window goes back to its
buffer unless the user picks this one.  When they do, the window is
selected on leaving the minibuffer, and
`agent-monitor-data--on-window-selection' remembers it."
  (when (and (eq (window-buffer window) (current-buffer))
             (not (active-minibuffer-window)))
    (setq agent-monitor-data--last-window window)))

(defun agent-monitor-data--on-window-selection (window)
  "Remember WINDOW if it was just selected and shows the current buffer.
Run buffer-locally from `window-selection-change-functions', which also
calls it for the window that lost selection; skip that one."
  (when (eq window (frame-selected-window (window-frame window)))
    (agent-monitor-data--on-window-buffer window)))

(defun agent-monitor-data--track-windows (buffer)
  "Start recording the windows that show BUFFER, once per buffer.
The hooks are buffer-local, so no other buffer is affected."
  (with-current-buffer buffer
    (unless (local-variable-p 'agent-monitor-data--last-window)
      (setq agent-monitor-data--last-window (get-buffer-window buffer))
      (add-hook 'window-buffer-change-functions
                #'agent-monitor-data--on-window-buffer nil t)
      (add-hook 'window-selection-change-functions
                #'agent-monitor-data--on-window-selection nil t))))

(defun agent-monitor-data-last-window (buffer)
  "Return the window that most recently showed BUFFER, or nil.
The window may since have been deleted; check `window-live-p'."
  (and (buffer-live-p buffer)
       (buffer-local-value 'agent-monitor-data--last-window buffer)))

;;; --- Async collect with generation control ---

(defvar agent-monitor-data--collect-generation 0
  "Monotonically increasing counter.
Incremented on each collect-async call.  Sentinels check their
captured generation against this value and discard stale results.")

(defvar agent-monitor-data--collect-process nil
  "The running `ps' or `lsof' process of the current collection.")

(defun agent-monitor-data--kill-pending ()
  "Kill the pending collection process and its buffer."
  (let ((proc agent-monitor-data--collect-process))
    (when (processp proc)
      (when (process-live-p proc)
        (delete-process proc))
      (let ((buf (process-buffer proc)))
        (when (buffer-live-p buf)
          (kill-buffer buf)))))
  (setq agent-monitor-data--collect-process nil))

(defun agent-monitor-data--run (command gen callback)
  "Run COMMAND asynchronously and call CALLBACK with its output.
The output includes stderr and is passed whatever the exit code: `lsof'
exits with 1 when one of the processes has gone, and the lines of the
others are still good.  It is nil when COMMAND was killed.  CALLBACK is
not called when a newer collection than GEN has started."
  (let ((buf (generate-new-buffer " *agent-monitor-collect*")))
    (setq agent-monitor-data--collect-process
          (make-process
           :name "agent-monitor-collect"
           :buffer buf
           :command command
           :noquery t
           :connection-type 'pipe
           :sentinel
           (lambda (proc _event)
             (when (memq (process-status proc) '(exit signal))
               (let ((output (and (buffer-live-p (process-buffer proc))
                                  (with-current-buffer (process-buffer proc)
                                    (buffer-string)))))
                 (when (buffer-live-p (process-buffer proc))
                   (kill-buffer (process-buffer proc)))
                 (when (= gen agent-monitor-data--collect-generation)
                   (setq agent-monitor-data--collect-process nil)
                   (funcall callback
                            (and (eq (process-status proc) 'exit)
                                 output))))))))))

(defun agent-monitor-data--collect-async (callback)
  "Collect the agents running in vterm and ghostel buffers asynchronously.
Call CALLBACK with the list of sessions.  A collection still running
is killed first, and its results are discarded."
  (agent-monitor-data--kill-pending)
  (let ((gen (cl-incf agent-monitor-data--collect-generation)))
    (agent-monitor-data--run
     '("ps" "-A" "-o" "pid=,ppid=,args=") gen
     (lambda (ps-output)
       (let* ((parsed (agent-monitor-data--parse-ps (or ps-output "")))
              (found (agent-monitor-data--agents-in-vterm
                      (car parsed) (cdr parsed)
                      (agent-monitor-data--get-terminal-buffers))))
         (if (null found)
             (funcall callback nil)
           (agent-monitor-data--run
            (list "lsof" "-a" "-d" "cwd" "-F" "pn" "-p"
                  (mapconcat (lambda (a) (number-to-string (car a))) found ","))
            gen
            (lambda (lsof-output)
              (funcall callback
                       (agent-monitor-data--make-sessions
                        found
                        (agent-monitor-data--parse-lsof (or lsof-output ""))))))))))))

(defun agent-monitor-data--make-sessions (found cwds)
  "Build sessions from FOUND, a list of (PID TYPE BUFFER).
CWDS is an alist PID -> working directory.  The name defaults to the
directory's last part, shown until the agent's data gives a title."
  (mapcar
   (lambda (agent)
     (let* ((cwd (cdr (assq (nth 0 agent) cwds)))
            (session (make-agent-monitor-session
                      :type (nth 1 agent)
                      :pid (nth 0 agent)
                      :vterm-buffer (nth 2 agent)
                      :cwd cwd
                      :name (if cwd (file-name-nondirectory (directory-file-name cwd)) "")
                      :status "running")))
       (agent-monitor-data-reenrich session)
       (agent-monitor-data--track-windows (nth 2 agent))
       session))
   found))

;;; --- Per-type dispatch ---

(defun agent-monitor-data--enrich (session)
  "Fill in SESSION's id, title, model, prompt, and reply from its agent's data."
  (condition-case err
      (pcase (agent-monitor-session-type session)
        ("claude" (agent-monitor-claude-enrich session))
        ("codex" (agent-monitor-codex-enrich session))
        ("agy" (agent-monitor-agy-enrich session)))
    (error
     (message "agent-monitor: %s enrich failed for %s: %s"
              (agent-monitor-session-type session)
              (agent-monitor-session-cwd session)
              (error-message-string err)))))

(defun agent-monitor-data-has-activity-source-p (session)
  "Return non-nil if SESSION's activity comes from outside OSC 7501.
Codex reports no message over OSC, so its hook record is used."
  (equal (agent-monitor-session-type session) "codex"))

(defun agent-monitor-data--activity (session)
  "Return SESSION's activity from its hook record, or nil."
  (when (agent-monitor-data-has-activity-source-p session)
    (condition-case nil
        (agent-monitor-codex-activity session)
      (error nil))))

;;; --- OSC 7501 overlay ---

(defconst agent-monitor-data--osc-apps
  '(("claude" . "claude-code") ("codex" . "codex") ("agy" . "antigravity"))
  "Session type -> the `app' its agent reports over OSC 7501.")

(defun agent-monitor-data-osc-status (state)
  "Map an OSC 7501 STATE to a dashboard status string."
  (pcase state
    ("working" "busy")
    ("blocked" "waiting")
    ("done" "done")
    ("idle" "idle")
    ("error" "error")
    (_ "running")))

(defun agent-monitor-data--osc-root (session)
  "Return the OSC 7501 root record of SESSION's buffer, or nil.
The record counts only when the reporting app matches the session type."
  (let* ((buf (agent-monitor-session-vterm-buffer session))
         (app (cdr (assoc (agent-monitor-session-type session) agent-monitor-data--osc-apps)))
         (root (and app (agent-monitor-osc-state buf))))
    (and root (equal (plist-get root :app) app) root)))

(defun agent-monitor-data-estimate-status (session)
  "Guess SESSION's status from its agent's data, reading it now.
Return \"idle\" or \"busy\", or nil when the agent's data cannot tell.
Only Claude's transcript is read for this."
  (condition-case nil
      (pcase (agent-monitor-session-type session)
        ("claude" (agent-monitor-claude-estimate-status session)))
    (error nil)))

(defun agent-monitor-data-reported-p (session)
  "Return non-nil if an OSC 7501 report sets SESSION's status now."
  (and (agent-monitor-data--osc-root session) t))

(defun agent-monitor-data-current-status (session &optional fresh)
  "Return SESSION's status from the latest OSC 7501 report, without storing it.
Unlike the `status' slot, this reflects reports that arrived after the
dashboard last drew SESSION.  Without a report, the status guessed from
the agent's data (the `estimated' slot, or with FRESH non-nil, guessed
again now with `agent-monitor-data-estimate-status'), or \"running\"
when there is none."
  (let ((root (agent-monitor-data--osc-root session)))
    (if root
        (agent-monitor-data-osc-status (plist-get root :state))
      (or (if fresh
              (agent-monitor-data-estimate-status session)
            (agent-monitor-session-estimated session))
          "running"))))

(defconst agent-monitor-data--osc-reply-types '("agy")
  "Session types whose message on a `done' report is their reply.
agy sends the first line of its reply there (checked with agy 1.5.32),
and keeps the reply itself where it cannot be read.")

(defun agent-monitor-data-osc-reply-p (session)
  "Return non-nil if SESSION's last reply is the one its agent reports.
That reply is only its first line; see `agent-monitor-data--osc-reply-types'."
  (member (agent-monitor-session-type session) agent-monitor-data--osc-reply-types))

(defun agent-monitor-data-apply-osc (session)
  "Set SESSION's status from the OSC 7501 report of its terminal buffer.
Applied only when the reporting app matches the session type, so a
buffer that switched agents, or a crashed agent that never cleared its
record, cannot leak a stale state.  Without a report the status is
the one guessed from the agent's data (the `estimated' slot), or
\"running\" when there is none.  A title in the report (agy sends its
conversation title) replaces the one read from the agent's data: it
belongs to this terminal, and arrives as soon as the agent has it.
For an agent whose reply is reported (`agent-monitor-data-osc-reply-p'),
the message of its newest `done' report is the last reply, and not what
it is doing.
Safe to call repeatedly."
  (let* ((buf (agent-monitor-session-vterm-buffer session))
         (root (agent-monitor-data--osc-root session))
         (osc-reply (agent-monitor-data-osc-reply-p session)))
    (when osc-reply
      (setf (agent-monitor-session-last-reply session) (plist-get root :done-msg)))
    (if root
        (let ((status (agent-monitor-data-osc-status (plist-get root :state)))
              (title (plist-get root :title))
              (msg (unless (and osc-reply (equal (plist-get root :state) "done"))
                     (plist-get root :msg))))
          (when (and title (not (string-empty-p title)))
            (setf (agent-monitor-session-title session) title))
          (setf (agent-monitor-session-status session) status
                (agent-monitor-session-blocked-kind session) (plist-get root :kind)
                (agent-monitor-session-progress session) (plist-get root :progress)
                (agent-monitor-session-state-since session) (plist-get root :since)
                (agent-monitor-session-children session) (agent-monitor-osc-children buf)
                (agent-monitor-session-reported session) t
                (agent-monitor-session-activity session)
                (or msg
                    (and (member status '("busy" "waiting"))
                         (agent-monitor-data--activity session)))))
      (setf (agent-monitor-session-status session)
            (or (agent-monitor-session-estimated session) "running")
            (agent-monitor-session-activity session) nil
            (agent-monitor-session-blocked-kind session) nil
            (agent-monitor-session-progress session) nil
            (agent-monitor-session-state-since session) nil
            (agent-monitor-session-children session) nil
            (agent-monitor-session-reported session) nil))))

(defun agent-monitor-data-reenrich (session)
  "Re-read SESSION's agent data, then set its status from OSC 7501."
  (agent-monitor-data--enrich session)
  (agent-monitor-data-apply-osc session))

;;; --- Reply history ---

(defvar agent-monitor-data-history-chunk 262144
  "Bytes of a transcript read at a time when going back through replies.")

(defconst agent-monitor-data--history-prompt-chunks 32
  "Extra chunks read at most to find the prompt of a reply.
A turn whose tools printed more than this is shown without its prompt.")

(cl-defstruct (agent-monitor-history
               (:constructor agent-monitor-data--new-history))
  ;; File read backward from its end.
  file
  ;; Function from a line of FILE to an event, or nil; see
  ;; `agent-monitor-data-make-history'.
  classify
  ;; Byte where the part read so far begins; 0 once all is read.
  offset
  ;; Events read so far, oldest first.
  events)

(defun agent-monitor-data-make-history (file classify)
  "Return a history of FILE, whose lines CLASSIFY turns into events.
An event is (prompt . TEXT), (reply . TEXT), (text . TEXT) for other
text the agent wrote, or, for an agent that asks the user questions
mid-turn, (ask . TEXT) for its questions and (tool) for any other tool
call or result.  (end) ends the turn under way, as when the user
interrupts it, and (cancel) takes back the prompt before it, as for
the output of a command run without the agent.
A question ends a turn whose reply is the text written right before it,
with no tool call between, or the questions when there is none; the
answer comes as the next prompt.
A turn not ended yet is the newest, its reply the last text written in
it, or nil before any.
CLASSIFY marks each TEXT with the time of its line, with
`agent-monitor-data-stamp-time'.
Nothing is read until a turn is asked for."
  (agent-monitor-data--new-history
   :file file :classify classify
   :offset (file-attribute-size (file-attributes file))))

(defun agent-monitor-data-stamp-time (text time)
  "Return TEXT, marked as written at TIME, an ISO 8601 string.
TEXT keeps the mark through a turn of the history (as `equal' ignores
it); `agent-monitor-data-text-time' reads it back."
  (if (and (stringp time) (not (string-empty-p text)))
      (propertize text 'agent-monitor-time time)
    text))

(defun agent-monitor-data-text-time (text)
  "Return the time TEXT was written, as a Lisp timestamp, or nil.
The time is the one `agent-monitor-data-stamp-time' marked TEXT with."
  (let ((time (and (stringp text) (not (string-empty-p text))
                   (get-text-property 0 'agent-monitor-time text))))
    (and time
         (condition-case nil
             (parse-iso8601-time-string time)
           (error nil)))))

(defun agent-monitor-data--read-lines-before (file end bytes)
  "Return (START . LINES), the whole lines of FILE that end by byte END.
At most BYTES are read, more if one line is longer; START is the byte
where the first line begins.  LINES are decoded as UTF-8, oldest first."
  (let (result)
    (while (not result)
      (let ((beg (max 0 (- end bytes))))
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally file nil beg end)
          (goto-char (point-min))
          ;; The last byte ends the line before END; a line starts
          ;; only after an earlier newline.
          (if (or (= beg 0) (search-forward "\n" (1- (point-max)) t))
              (setq result
                    (cons (+ beg (1- (point)))
                          (split-string
                           (decode-coding-string
                            (buffer-substring (point) (point-max)) 'utf-8)
                           "\n" t)))
            (setq bytes (* 2 bytes))))))
    result))

(defun agent-monitor-data--history-load (history)
  "Read the chunk of HISTORY's file before what is read.
Return non-nil if there was more to read."
  (let ((offset (agent-monitor-history-offset history))
        (file (agent-monitor-history-file history)))
    (when (and offset (> offset 0) (file-readable-p file))
      (let ((read (agent-monitor-data--read-lines-before
                   file offset agent-monitor-data-history-chunk)))
        (setf (agent-monitor-history-offset history) (car read)
              (agent-monitor-history-events history)
              (append (delq nil (mapcar (agent-monitor-history-classify history)
                                        (cdr read)))
                      (agent-monitor-history-events history)))
        t))))

(defun agent-monitor-data--history-turns (history)
  "Return the turns read from HISTORY, newest first, as (PROMPT . REPLY).
A reply's prompt is the last prompt before it; nil when that lies
before what is read.  See `agent-monitor-data-make-history' for how a
question makes a turn, and for the turn not ended yet."
  ;; TEXTS: text since the last tool call, for a question.  LATEST: the
  ;; last text of the turn under way.  OPEN: a prompt has no reply yet.
  (let (prompt texts latest open turns)
    (dolist (event (agent-monitor-history-events history))
      (cl-case (car event)
        (prompt (setq prompt (cdr event) texts nil latest nil open t))
        (reply (push (cons prompt (cdr event)) turns)
               (setq texts nil latest nil open nil))
        (text (push (cdr event) texts)
              (setq latest (cdr event)))
        (ask (let ((reply (if texts
                              (mapconcat #'identity (nreverse texts) "\n\n")
                            (cdr event))))
               (unless (string-empty-p reply)
                 (push (cons prompt reply) turns))
               (setq texts nil latest nil open nil)))
        (end (when open
               (push (cons prompt latest) turns))
             (setq texts nil latest nil open nil))
        (cancel (setq texts nil latest nil open nil))
        (t (setq texts nil))))
    (when open
      (push (cons prompt latest) turns))
    turns))

(defun agent-monitor-data-history-turn (history index)
  "Return turn INDEX of HISTORY, 0 being the newest, or nil.
Read back through the file as far as needed, and a little further for
the turn's prompt."
  (let ((turns (agent-monitor-data--history-turns history))
        (extra agent-monitor-data--history-prompt-chunks))
    (while (and (or (<= (length turns) index)
                    (and (null (car (nth index turns)))
                         (>= (setq extra (1- extra)) 0)))
                (agent-monitor-data--history-load history))
      (setq turns (agent-monitor-data--history-turns history)))
    (nth index turns)))

(defun agent-monitor-data-history (session)
  "Return the reply history of SESSION, or nil if its agent keeps none."
  (pcase (agent-monitor-session-type session)
    ("claude" (agent-monitor-claude-history session))
    ("codex" (agent-monitor-codex-history session))))

;;; --- Detail ---

(defun agent-monitor-data--get-detail (session)
  "Return the detail text for SESSION."
  (concat
   (format "Status reported: %s\n"
           (cond ((agent-monitor-session-reported session) "yes (OSC 7501)")
                 ((agent-monitor-session-estimated session)
                  "no (estimated from transcript)")
                 (t "no")))
   (pcase (agent-monitor-session-type session)
     ("claude" (agent-monitor-claude-detail session))
     ("codex" (agent-monitor-codex-detail session))
     ("agy" (agent-monitor-agy-detail session))
     (type (format "No detail available for %s" type)))
   (let ((reply (agent-monitor-session-last-reply session)))
     (if (and reply (not (string-empty-p reply)))
         (concat "\n--- Last Reply ---\n\n" reply "\n")
       ""))))

(provide 'agent-monitor-data)
;;; agent-monitor-data.el ends here
