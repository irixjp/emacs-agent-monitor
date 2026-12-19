;;; agent-monitor-osc.el --- OSC 7501 program status for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Agents such as Claude Code and Codex report their own state with the
;; Program Status Protocol (OSC 7501): idle / working / done / blocked /
;; error, an optional reason, a short message, and child records for
;; subagents.  Claude only reports after the terminal answers its
;; `ESC ] 7501 ; ?' probe, which vterm (libvterm) does not do.
;;
;; `agent-monitor-osc-mode' adds :before advice to `vterm--filter' once
;; vterm is loaded (the mode never loads it).  The advice answers the
;; probe ahead of the DA1 reply that libvterm sends for the query that
;; follows it, and keeps the latest report per vterm buffer.
;; The output handed to vterm is never modified.
;;
;; ghostel parses OSC 7501 itself, answers the probe, and keeps the
;; records in `ghostel-program-status'.  For a ghostel buffer the records
;; are read from there; the mode only adds a function to
;; `ghostel-program-status-functions' that remembers since when each
;; record holds its state and announces the change.
;;
;; Wire grammar follows Orca's implementation
;; (src/shared/program-status/protocol.ts in stablyai/orca).

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar vterm-exit-functions)
(defvar ghostel-program-status)
(defvar ghostel-program-status-functions)
(defvar agent-monitor-osc-mode)

(defgroup agent-monitor-osc nil
  "OSC 7501 program status for agent-monitor."
  :group 'agent-monitor
  :prefix "agent-monitor-osc-")

(defconst agent-monitor-osc--query-reply
  "\e]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\e\\"
  "Reply to the probe, listing the states and kinds this terminal accepts.")

(defconst agent-monitor-osc--states '("idle" "working" "done" "blocked" "error"))
(defconst agent-monitor-osc--kinds '("permission" "question" "auth"))

(defconst agent-monitor-osc--max-body-bytes 4087
  "The spec caps a sequence at 4096 bytes; the prefix and ST take 9.")
(defconst agent-monitor-osc--max-msg-decoded 2048)
(defconst agent-monitor-osc--max-title-decoded 192)
(defconst agent-monitor-osc--max-id-length 128)
(defconst agent-monitor-osc--max-id-depth 8)

(defcustom agent-monitor-osc-text-max-length 400
  "Messages and titles longer than this are cut for display."
  :type 'integer
  :group 'agent-monitor-osc)

(defconst agent-monitor-osc--seq-re "\e]7501;\\([^\a\e]*\\)\\(?:\a\\|\e\\\\\\)"
  "A complete OSC 7501 sequence ended by BEL or ST.")

(defconst agent-monitor-osc--prefix-tail-re
  "\e\\(?:]\\(?:7\\(?:5\\(?:0\\(?:1;?\\)?\\)?\\)?\\)?\\)?\\'"
  "A chunk ending in the first bytes of the OSC 7501 prefix.")

(defconst agent-monitor-osc--open-seq-re "\e]7501;[^\a\e]*\e?\\'"
  "A chunk ending inside an OSC 7501 body or between ESC and backslash.")

(defconst agent-monitor-osc--invisible-re
  "[\u200B-\u200F\u202A-\u202E\u2060-\u2069\uFEFF]"
  "Formatting characters that could disguise displayed text.")

(defvar agent-monitor-osc-change-functions nil
  "Abnormal hook run with the terminal buffer whose reported status changed.")

(defvar-local agent-monitor-osc--pending nil
  "Unfinished OSC 7501 bytes carried over from the previous chunk.")

(defvar-local agent-monitor-osc--root nil
  "Plist of the program's own record: :state :kind :msg :title :app :since.
Also :done-msg, the message of the newest `done' report, kept through
the reports after it.")

(defvar-local agent-monitor-osc--children nil
  "Alist (ID . PLIST) of child records in arrival order.")

(defvar-local agent-monitor-osc--ghostel-memo nil
  "Alist (ID . PLIST) about the records of a ghostel buffer, in arrival order.
ID is \"\" for the root.  PLIST has :state (a symbol) and :since, the
time the record entered that state, :app and :title, the last ones the
record carried, :done-msg, the message of its newest `done' report
\(ghostel drops it when it turns `done' into `idle'), and :stale,
non-nil for a child left behind when the root went idle.")

;;; --- Parsing ---

(defun agent-monitor-osc--decode-text (encoded max-decoded)
  "Decode base64 UTF-8 ENCODED, or return :invalid.
Text over MAX-DECODED bytes or containing control characters is invalid."
  (let ((unpadded (replace-regexp-in-string "=+\\'" "" encoded)))
    (if (= (% (length unpadded) 4) 1)
        :invalid
      (let ((bytes (condition-case nil
                       (base64-decode-string
                        (concat unpadded
                                (make-string (% (- 4 (% (length unpadded) 4)) 4) ?=)))
                     (error nil))))
        (if (or (null bytes) (> (length bytes) max-decoded))
            :invalid
          (let ((text (decode-coding-string bytes 'utf-8-unix t)))
            (if (or (string-match-p "[[:cntrl:]\u007f-\u009f]" text)
                    (cl-some (lambda (c) (>= c #x3fff80)) text))
                :invalid
              text)))))))

(defun agent-monitor-osc--valid-id-p (id)
  "Return non-nil if ID is a valid record id."
  (let ((segments (split-string id "/")))
    (and (<= (length id) agent-monitor-osc--max-id-length)
         (<= (length segments) agent-monitor-osc--max-id-depth)
         (cl-every (lambda (s) (string-match-p "\\`[A-Za-z0-9_.+-]\\{1,32\\}\\'" s))
                   segments))))

(defun agent-monitor-osc-parse-body (body)
  "Parse BODY, the text between `ESC ] 7501 ;' and the terminator.
Return (query), (report . PLIST), or nil when the body must be ignored.
PLIST has :id (nil for the root record) :state and, when present,
:kind :progress :app :msg :title."
  (cond
   ((> (string-bytes body) agent-monitor-osc--max-body-bytes) nil)
   ((string= (string-trim body) "?") '(query))
   (t
    (let (pairs id msg title invalid)
      (dolist (pair (split-string body ":"))
        (let ((eq (string-search "=" pair)))
          (when (and eq (not invalid))
            (let ((key (string-trim (substring pair 0 eq)))
                  (val (string-trim (substring pair (1+ eq)))))
              (cond
               ;; A malformed id voids the report so it cannot overwrite the root.
               ((equal key "id")
                (if (agent-monitor-osc--valid-id-p val)
                    (setq id val)
                  (setq invalid t)))
               ((not (and (string-match-p "\\`[a-z]+\\'" key)
                          (string-match-p "\\`[A-Za-z0-9_.,+/=-]*\\'" val))))
               ((member key '("msg" "title"))
                (let ((text (agent-monitor-osc--decode-text
                             val (if (equal key "msg")
                                     agent-monitor-osc--max-msg-decoded
                                   agent-monitor-osc--max-title-decoded))))
                  (cond ((eq text :invalid) (setq invalid t))
                        ((equal key "msg") (setq msg text))
                        (t (setq title text)))))
               (t (push (cons key val) pairs)))))))
      (let ((state (cdr (assoc "state" pairs)))
            (kind (cdr (assoc "kind" pairs)))
            (progress (cdr (assoc "progress" pairs)))
            (app (cdr (assoc "app" pairs))))
        (when (and (not invalid)
                   state
                   (or (equal state "clear") (member state agent-monitor-osc--states)))
          (cons 'report
                (append
                 (list :id id :state state)
                 (when (and (equal state "blocked") (member kind agent-monitor-osc--kinds))
                   (list :kind kind))
                 (when (and (member state '("working" "blocked"))
                            progress
                            (string-match "\\`0*\\([0-9]\\{1,3\\}\\)\\'" progress)
                            (<= (string-to-number (match-string 1 progress)) 100))
                   (list :progress (string-to-number (match-string 1 progress))))
                 (when (and app (string-match-p "\\`[A-Za-z0-9_.+-]\\{1,32\\}\\'" app))
                   (list :app app))
                 (when msg (list :msg msg))
                 (when title (list :title title))))))))))

(defun agent-monitor-osc-display-text (text)
  "Return TEXT made safe and bounded for display, or nil when empty."
  (when text
    (let ((clean (string-trim (replace-regexp-in-string
                               agent-monitor-osc--invisible-re "" text))))
      (cond
       ((string-empty-p clean) nil)
       ((> (length clean) agent-monitor-osc-text-max-length)
        (concat (substring clean 0 (1- agent-monitor-osc-text-max-length)) "…"))
       (t clean)))))

;;; --- Per-buffer records ---

(defun agent-monitor-osc--record (report old now)
  "Build a record from REPORT, keeping OLD's :since while the state holds.
NOW is the time of the report."
  (let ((state (plist-get report :state))
        (msg (agent-monitor-osc-display-text (plist-get report :msg))))
    (list :state state
          :kind (plist-get report :kind)
          :progress (plist-get report :progress)
          :app (or (plist-get report :app) (plist-get old :app))
          :msg msg
          :done-msg (if (equal state "done") msg (plist-get old :done-msg))
          :title (or (agent-monitor-osc-display-text (plist-get report :title))
                     (plist-get old :title))
          :since (if (and old (equal (plist-get old :state) state))
                     (plist-get old :since)
                   now))))

(defun agent-monitor-osc--same-p (a b)
  "Return non-nil when records A and B would display the same."
  (and a b
       (cl-every (lambda (k) (equal (plist-get a k) (plist-get b k)))
                 '(:state :kind :progress :msg :title))))

(defun agent-monitor-osc--apply-report (report)
  "Store REPORT in the current buffer.  Return non-nil if anything changed."
  (let ((id (plist-get report :id))
        (state (plist-get report :state))
        (now (float-time)))
    (if (null id)
        (cond
         ((equal state "clear")
          (when (or agent-monitor-osc--root agent-monitor-osc--children)
            (setq agent-monitor-osc--root nil
                  agent-monitor-osc--children nil)
            t))
         (t
          (let ((old agent-monitor-osc--root))
            (setq agent-monitor-osc--root (agent-monitor-osc--record report old now))
            ;; idle follows a start or an interrupt; children it left behind are stale.
            (when (and (equal state "idle") agent-monitor-osc--children)
              (setq agent-monitor-osc--children nil
                    old nil))
            (not (agent-monitor-osc--same-p old agent-monitor-osc--root)))))
      (let* ((cell (assoc id agent-monitor-osc--children))
             (old (cdr cell)))
        (if (equal state "clear")
            (when cell
              (setq agent-monitor-osc--children (delq cell agent-monitor-osc--children))
              t)
          (let ((new (agent-monitor-osc--record report old now)))
            (if cell
                (setcdr cell new)
              (setq agent-monitor-osc--children
                    (append agent-monitor-osc--children (list (cons id new)))))
            (not (agent-monitor-osc--same-p old new))))))))

(defun agent-monitor-osc--consume (process text)
  "Handle every OSC 7501 sequence in TEXT for PROCESS in the current buffer.
Keep an unfinished trailing sequence for the next chunk."
  (let ((start 0)
        changed)
    (while (string-match agent-monitor-osc--seq-re text start)
      (let ((body (match-string 1 text)))
        (setq start (match-end 0))
        (pcase (agent-monitor-osc-parse-body body)
          (`(query)
           (when (and process agent-monitor-osc-mode)
             (process-send-string process agent-monitor-osc--query-reply)))
          (`(report . ,report)
           (when (agent-monitor-osc--apply-report report)
             (setq changed t))))))
    (setq agent-monitor-osc--pending
          (let ((rest (cond
                       ((and (string-search "\e]7501;" text start)
                             (string-match agent-monitor-osc--open-seq-re text start))
                        (substring text (match-beginning 0)))
                       ((string-match agent-monitor-osc--prefix-tail-re text
                                      (max start (- (length text) 7)))
                        (substring text (match-beginning 0))))))
            ;; An open body past the cap can never complete.
            (and rest (<= (string-bytes rest) (+ agent-monitor-osc--max-body-bytes 9)) rest)))
    (when changed
      (run-hook-with-args 'agent-monitor-osc-change-functions (current-buffer)))))

(defun agent-monitor-osc--scan (process input)
  "Advice for `vterm--filter': read OSC 7501 from PROCESS's INPUT."
  (condition-case err
      (let ((buf (process-buffer process)))
        (when (and (buffer-live-p buf)
                   (or (buffer-local-value 'agent-monitor-osc--pending buf)
                       (string-search "\e]7501" input)
                       (string-search "\e" input (max 0 (- (length input) 7)))))
          (with-current-buffer buf
            (agent-monitor-osc--consume process
                                   (if agent-monitor-osc--pending
                                       (concat agent-monitor-osc--pending input)
                                     input)))))
    (error
     (message "agent-monitor-osc: %s" (error-message-string err)))))

(defun agent-monitor-osc--on-exit (buffer _event)
  "Forget the records of BUFFER when its process exits."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (or agent-monitor-osc--root agent-monitor-osc--children)
        (setq agent-monitor-osc--root nil
              agent-monitor-osc--children nil
              agent-monitor-osc--pending nil)
        (run-hook-with-args 'agent-monitor-osc-change-functions buffer)))))

;;; --- ghostel ---

(defun agent-monitor-osc--ghostel-p (buffer)
  "Return non-nil if BUFFER is a ghostel terminal."
  (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'ghostel-mode))

(defun agent-monitor-osc--ghostel-change (id _old new)
  "Remember record ID becoming NEW in the current ghostel buffer, and announce it.
A member of `ghostel-program-status-functions'.  NEW is nil when the
record was removed."
  (condition-case err
      (let ((cell (assoc id agent-monitor-osc--ghostel-memo)))
        (if (null new)
            (setq agent-monitor-osc--ghostel-memo
                  (delq cell agent-monitor-osc--ghostel-memo))
          (let* ((state (plist-get new :state))
                 (memo (cdr cell))
                 (since (if (and memo (eq (plist-get memo :state) state))
                            (plist-get memo :since)
                          (float-time)))
                 (entry (list :state state :since since
                              :app (or (plist-get new :app) (plist-get memo :app))
                              :title (or (plist-get new :title) (plist-get memo :title))
                              :done-msg (if (eq state 'done)
                                            (plist-get new :msg)
                                          (plist-get memo :done-msg)))))
            (if cell
                (setcdr cell entry)
              (setq agent-monitor-osc--ghostel-memo
                    (append agent-monitor-osc--ghostel-memo (list (cons id entry)))))
            ;; As with vterm, idle leaves the children it finds behind.
            (when (and (string-empty-p id) (eq state 'idle))
              (dolist (c agent-monitor-osc--ghostel-memo)
                (unless (string-empty-p (car c))
                  (setcdr c (plist-put (cdr c) :stale t)))))))
        (run-hook-with-args 'agent-monitor-osc-change-functions (current-buffer)))
    (error
     (message "agent-monitor-osc: %s" (error-message-string err)))))

(defun agent-monitor-osc--ghostel-record (record memo)
  "Return ghostel RECORD in the form of `agent-monitor-osc--root'.
MEMO is what `agent-monitor-osc--ghostel-change' remembered about it."
  (let ((state (plist-get record :state))
        (kind (plist-get record :kind)))
    (list :state (symbol-name state)
          :kind (and kind (symbol-name kind))
          :progress (plist-get record :progress)
          :app (or (plist-get record :app) (plist-get memo :app))
          :msg (agent-monitor-osc-display-text (plist-get record :msg))
          ;; A done record carries its message itself, also before the
          ;; change function has seen it.
          :done-msg (agent-monitor-osc-display-text
                     (if (eq state 'done)
                         (plist-get record :msg)
                       (plist-get memo :done-msg)))
          :title (agent-monitor-osc-display-text
                  (or (plist-get record :title) (plist-get memo :title)))
          :since (and (eq (plist-get memo :state) state)
                      (plist-get memo :since)))))

(defun agent-monitor-osc--ghostel-children (buffer)
  "Return the child records of ghostel BUFFER as (ID . PLIST).
Children seen by `agent-monitor-osc--ghostel-change' come in arrival
order after the others; those left behind by an idle root are dropped."
  (let* ((records (buffer-local-value 'ghostel-program-status buffer))
         (memos (buffer-local-value 'agent-monitor-osc--ghostel-memo buffer))
         (known (cl-remove-if-not (lambda (m) (assoc (car m) records)) memos))
         (unknown (cl-remove-if (lambda (r) (or (string-empty-p (car r))
                                                (assoc (car r) memos)))
                                records))
         result)
    (dolist (r (reverse unknown))
      (push (cons (car r) (agent-monitor-osc--ghostel-record (cdr r) nil)) result))
    (dolist (m known)
      (unless (or (string-empty-p (car m)) (plist-get (cdr m) :stale))
        (push (cons (car m) (agent-monitor-osc--ghostel-record
                             (cdr (assoc (car m) records)) (cdr m)))
              result)))
    (nreverse result)))

(defun agent-monitor-osc--ghostel-hook ()
  "Add `agent-monitor-osc--ghostel-change' while the mode is on.
Run once ghostel is loaded: adding to its hook earlier would bind the
hook before its `defcustom', which then keeps nil for ghostel's own
functions."
  (when agent-monitor-osc-mode
    (add-hook 'ghostel-program-status-functions #'agent-monitor-osc--ghostel-change)))

;;; --- Public API ---

(defun agent-monitor-osc-state (buffer)
  "Return the root record plist reported in BUFFER, or nil."
  (and (buffer-live-p buffer)
       (if (agent-monitor-osc--ghostel-p buffer)
           (let ((record (cdr (assoc "" (buffer-local-value
                                         'ghostel-program-status buffer)))))
             (and record
                  (agent-monitor-osc--ghostel-record
                   record (cdr (assoc "" (buffer-local-value
                                         'agent-monitor-osc--ghostel-memo buffer))))))
         (buffer-local-value 'agent-monitor-osc--root buffer))))

(defun agent-monitor-osc-children (buffer)
  "Return child record plists of BUFFER, each with :id, in arrival order."
  (and (buffer-live-p buffer)
       (mapcar (lambda (cell) (cons :id (cons (car cell) (cdr cell))))
               (if (agent-monitor-osc--ghostel-p buffer)
                   (agent-monitor-osc--ghostel-children buffer)
                 (buffer-local-value 'agent-monitor-osc--children buffer)))))

;;; --- Turning the mode on and off ---

(defun agent-monitor-osc--vterm-hook ()
  "Read OSC 7501 from vterm's output while the mode is on.
Run once vterm is loaded, so turning the mode on never loads vterm."
  (when agent-monitor-osc-mode
    (if (fboundp 'vterm--filter)
        (progn
          (advice-add 'vterm--filter :before #'agent-monitor-osc--scan)
          (add-hook 'vterm-exit-functions #'agent-monitor-osc--on-exit))
      (display-warning 'agent-monitor "vterm--filter not found; OSC 7501 in vterm disabled"))))

;;;###autoload
(define-minor-mode agent-monitor-osc-mode
  "Record the program status agents report over OSC 7501.
In vterm, answer their probe and read the reports from the output;
enable it before starting agents there: Claude Code probes only at
startup.  ghostel answers the probe and keeps the reports itself.
Neither terminal is loaded by the mode; it starts working in each once
that terminal is loaded."
  :global t
  :group 'agent-monitor-osc
  (if agent-monitor-osc-mode
      (let ((vterm (or (featurep 'vterm) (locate-library "vterm")))
            (ghostel (or (featurep 'ghostel-status) (locate-library "ghostel"))))
        (when vterm
          (with-eval-after-load 'vterm
            (agent-monitor-osc--vterm-hook)))
        (when ghostel
          (with-eval-after-load 'ghostel-status
            (agent-monitor-osc--ghostel-hook)))
        (unless (or vterm ghostel)
          (setq agent-monitor-osc-mode nil)
          (display-warning 'agent-monitor
                           "Neither vterm nor ghostel found; OSC 7501 disabled")))
    (advice-remove 'vterm--filter #'agent-monitor-osc--scan)
    ;; `remove-hook' would bind an unloaded hook to nil, which its
    ;; `defcustom' then keeps; see `agent-monitor-osc--ghostel-hook'.
    (when (boundp 'vterm-exit-functions)
      (remove-hook 'vterm-exit-functions #'agent-monitor-osc--on-exit))
    (when (boundp 'ghostel-program-status-functions)
      (remove-hook 'ghostel-program-status-functions
                   #'agent-monitor-osc--ghostel-change))))

(provide 'agent-monitor-osc)
;;; agent-monitor-osc.el ends here
