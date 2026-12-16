;;; agent-monitor-notify-test.el --- Tests for agent-monitor-notify  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-notify-test.el -f ert-run-tests-batch-and-exit
;;
;; Window change functions do not run in batch mode; the tests call them
;; directly.  Whether a buffer is looked at depends on frame focus, which
;; the tests set through `frame-focus-state'.

;;; Code:

(require 'ert)
(require 'agent-monitor)

(defmacro agent-monitor-notify-test--with-buffer (var &rest body)
  "Run BODY with VAR bound to a fresh terminal-like buffer.
Notifications are collected as (BUFFER TITLE BODY) in NOTIFIED, newest
first, and the frame has focus."
  (declare (indent 1))
  `(let* ((,var (generate-new-buffer "notify-test"))
          (notified nil)
          (agent-monitor-notify-function
           (lambda (title body) (push (list (current-buffer) title body) notified))))
     (cl-letf (((symbol-function 'frame-focus-state) (lambda (&rest _) t)))
       (unwind-protect (progn ,@body)
         (with-current-buffer ,var
           (when (timerp agent-monitor-notify--timer)
             (cancel-timer agent-monitor-notify--timer))
           (dolist (w agent-monitor-notify--watchers)
             (cancel-timer (nth 2 w))))
         (kill-buffer ,var)))))

(defun agent-monitor-notify-test--report (buf body)
  "Feed the OSC 7501 report BODY to BUF as vterm output would."
  (with-current-buffer buf
    (agent-monitor-osc--consume nil (concat "\e]7501;" body "\e\\"))))

(defun agent-monitor-notify-test--msg (text)
  "Return TEXT base64-encoded for a msg= field."
  (base64-encode-string (encode-coding-string text 'utf-8) t))

(ert-deftest agent-monitor-notify-test-unseen-done-notifies-once ()
  (agent-monitor-notify-test--with-buffer buf
    (agent-monitor-notify-test--report buf "state=working:app=claude-code")
    (should-not (agent-monitor-notify-unread-p buf))
    (agent-monitor-notify-test--report
     buf (concat "state=done:app=claude-code:msg="
                 (agent-monitor-notify-test--msg "All tests pass")))
    ;; Not shown in any window: unread, and a notification is pending.
    (should (agent-monitor-notify-unread-p buf))
    (should (timerp (buffer-local-value 'agent-monitor-notify--timer buf)))
    (should-not notified)
    (agent-monitor-notify--fire buf "done")
    (should (equal notified `((,buf ,(buffer-name buf) "DONE: All tests pass"))))
    ;; Within the cooldown, another state sends nothing, but marks.
    (agent-monitor-notify-test--report buf "state=working:app=claude-code")
    (should-not (agent-monitor-notify-unread-p buf))
    (agent-monitor-notify-test--report buf "state=blocked:kind=permission:app=claude-code")
    (should (agent-monitor-notify-unread-p buf))
    (agent-monitor-notify--fire buf "blocked")
    (should (= (length notified) 1))
    ;; After it, the next one goes out.
    (with-current-buffer buf (setq agent-monitor-notify--last-time 0))
    (agent-monitor-notify--fire buf "blocked")
    (should (equal (nth 2 (car notified)) "ASKING (permission)"))))

(ert-deftest agent-monitor-notify-test-state-left-before-delay ()
  (agent-monitor-notify-test--with-buffer buf
    (agent-monitor-notify-test--report buf "state=blocked:kind=permission:app=claude-code")
    (should (agent-monitor-notify-unread-p buf))
    ;; Granted at once: the pending notification is dropped.
    (agent-monitor-notify-test--report buf "state=working:app=claude-code")
    (should-not (buffer-local-value 'agent-monitor-notify--timer buf))
    (should-not (agent-monitor-notify-unread-p buf))
    (agent-monitor-notify--fire buf "blocked")
    (should-not notified)))

(ert-deftest agent-monitor-notify-test-seen-buffer ()
  (agent-monitor-notify-test--with-buffer buf
    (save-window-excursion
      (switch-to-buffer buf)
      (agent-monitor-notify-test--report buf "state=done:app=claude-code")
      (should-not (agent-monitor-notify-unread-p buf))
      (should-not (buffer-local-value 'agent-monitor-notify--timer buf)))
    ;; Shown but the frame has no focus: not seen.
    (save-window-excursion
      (switch-to-buffer buf)
      (cl-letf (((symbol-function 'frame-focus-state) (lambda (&rest _) nil)))
        (agent-monitor-notify-test--report buf "state=working:app=claude-code")
        (agent-monitor-notify-test--report buf "state=error:app=claude-code")
        (should (agent-monitor-notify-unread-p buf))
        (agent-monitor-notify--fire buf "error")
        (should (equal (nth 2 (car notified)) "ERROR"))))))

(ert-deftest agent-monitor-notify-test-seen-before-delay ()
  (agent-monitor-notify-test--with-buffer buf
    (agent-monitor-notify-test--report buf "state=done:app=claude-code")
    (should (agent-monitor-notify-unread-p buf))
    ;; Looked at before the delay ends, with no window hook run: cleared
    ;; when the notification would go out.
    (save-window-excursion
      (switch-to-buffer buf)
      (agent-monitor-notify--fire buf "done"))
    (should-not notified)
    (should-not (agent-monitor-notify-unread-p buf))))

(ert-deftest agent-monitor-notify-test-not-an-agent ()
  ;; A record without an app (ghostel maps ConEmu progress onto one).
  (agent-monitor-notify-test--with-buffer buf
    (agent-monitor-notify-test--report buf "state=error")
    (should-not (agent-monitor-notify-unread-p buf))
    (should-not (buffer-local-value 'agent-monitor-notify--timer buf))))

(ert-deftest agent-monitor-notify-test-states-option ()
  (agent-monitor-notify-test--with-buffer buf
    (let ((agent-monitor-notify-states '("blocked")))
      (agent-monitor-notify-test--report buf "state=done:app=codex")
      ;; Still marked, but no notification.
      (should (agent-monitor-notify-unread-p buf))
      (should-not (buffer-local-value 'agent-monitor-notify--timer buf)))))

(ert-deftest agent-monitor-notify-test-mark-cleared ()
  (agent-monitor-notify-test--with-buffer buf
    (let (changes)
      (let ((agent-monitor-notify-change-functions (list (lambda (b) (push b changes)))))
        (agent-monitor-notify-test--report buf "state=done:app=claude-code")
        (should (equal changes (list buf)))
        (with-current-buffer buf
          ;; The hooks that clear it are buffer-local.
          (should (memq #'agent-monitor-notify--on-window window-buffer-change-functions))
          (should-not (memq #'agent-monitor-notify--on-window
                            (default-value 'window-buffer-change-functions)))
          (should-not (memq #'agent-monitor-notify--on-command
                            (default-value 'post-command-hook))))
        ;; A window change elsewhere: still unread.
        (with-current-buffer buf
          (run-hook-with-args 'window-buffer-change-functions (selected-window)))
        (should (agent-monitor-notify-unread-p buf))
        ;; Shown in the selected window of the focused frame: read.
        (save-window-excursion
          (switch-to-buffer buf)
          (run-hook-with-args 'window-buffer-change-functions (selected-window)))
        (should-not (agent-monitor-notify-unread-p buf))
        (should (equal changes (list buf buf)))
        ;; A key pressed in the buffer clears it too.
        (agent-monitor-notify-test--report buf "state=working:app=claude-code")
        (agent-monitor-notify-test--report buf "state=done:app=claude-code")
        (should (agent-monitor-notify-unread-p buf))
        (with-current-buffer buf (run-hooks 'post-command-hook))
        (should-not (agent-monitor-notify-unread-p buf))
        ;; The process exits: the record goes, and so does the mark.
        (agent-monitor-notify-test--report buf "state=working:app=claude-code")
        (agent-monitor-notify-test--report buf "state=done:app=claude-code")
        (agent-monitor-osc--on-exit buf "finished\n")
        (should-not (agent-monitor-notify-unread-p buf))))))

(ert-deftest agent-monitor-notify-test-watch ()
  (agent-monitor-notify-test--with-buffer buf
    (let (got)
      (agent-monitor-notify-test--report buf "state=done:app=claude-code")
      (agent-monitor-notify-watch buf 10 (lambda (s) (equal s "working"))
                                  (lambda (s) (push s got)))
      ;; A change the predicate rejects keeps it waiting.
      (agent-monitor-notify-test--report buf "state=idle:app=claude-code")
      (should-not got)
      (agent-monitor-notify-test--report buf "state=working:app=claude-code")
      (should (equal got '("working")))
      (should-not (buffer-local-value 'agent-monitor-notify--watchers buf))
      ;; No change in time: called with `timeout'.
      (agent-monitor-notify-watch buf 0.05 #'identity (lambda (s) (push s got)))
      (sleep-for 0.2)
      (should (equal got '(timeout "working")))
      (should-not (buffer-local-value 'agent-monitor-notify--watchers buf)))))

;;; --- ghostel ---

;; ghostel is not loaded: its native module cannot run in batch.  As in
;; agent-monitor-ghostel-test.el, a stand-in keeps records as ghostel does.

(define-derived-mode ghostel-mode fundamental-mode "Ghostel"
  "Stand-in for ghostel's major mode.")

(defvar-local ghostel-program-status nil)

(defun agent-monitor-notify-test--ghostel-set (buf record)
  "Set BUF's root record to RECORD as ghostel does, then run the change function."
  (with-current-buffer buf
    (let ((old (cdr (assoc "" ghostel-program-status))))
      (setq ghostel-program-status
            (cons (cons "" record) (assoc-delete-all "" ghostel-program-status)))
      (agent-monitor-osc--ghostel-change "" old record))))

(ert-deftest agent-monitor-notify-test-ghostel ()
  (agent-monitor-notify-test--with-buffer buf
    (with-current-buffer buf (ghostel-mode))
    (agent-monitor-notify-test--ghostel-set buf '(:state working :app "claude-code"))
    (agent-monitor-notify-test--ghostel-set buf '(:state blocked :kind question
                                                         :app "claude-code"))
    (should (agent-monitor-notify-unread-p buf))
    ;; ghostel's own notifier is not on its hook (or ghostel is not
    ;; loaded): agent-monitor notifies.
    (should-not (agent-monitor-notify--ghostel-notifies-p buf))
    (agent-monitor-notify--fire buf "blocked")
    (should (equal (nth 2 (car notified)) "ASKING (question)"))
    ;; ghostel acknowledges DONE as IDLE once looked at: read.
    (agent-monitor-notify-test--ghostel-set buf '(:state done :app "claude-code"))
    (should (agent-monitor-notify-unread-p buf))
    (agent-monitor-notify-test--ghostel-set buf '(:state idle :app "claude-code"))
    (should-not (agent-monitor-notify-unread-p buf))
    ;; With `ghostel-status-notify' on ghostel's hook, ghostel notifies
    ;; and agent-monitor does not; the mark is kept all the same.
    (defvar ghostel-program-status-functions)
    (let ((ghostel-program-status-functions '(ghostel-status-mode-line ghostel-status-notify)))
      (setq notified nil)
      (with-current-buffer buf (setq agent-monitor-notify--last-time 0))
      (should (agent-monitor-notify--ghostel-notifies-p buf))
      (agent-monitor-notify-test--ghostel-set buf '(:state error :app "claude-code"))
      (should (agent-monitor-notify-unread-p buf))
      (agent-monitor-notify--fire buf "error")
      (should-not notified))))

(ert-deftest agent-monitor-notify-test-default-function ()
  (let (commands messages)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args) (push (plist-get args :command) commands)))
              ((symbol-function 'message)
               (lambda (&rest args) (push (apply #'format args) messages)))
              ((symbol-function 'executable-find) (lambda (_) "/usr/bin/osascript")))
      ;; Batch: printed only.
      (agent-monitor-notify-default "buf" "DONE")
      (should (equal messages '("buf: DONE")))
      (should-not commands)
      (let ((noninteractive nil)
            (system-type 'darwin))
        (agent-monitor-notify-default "buf \" & x" "say \"hi\""))
      ;; The texts are arguments, never part of the script.
      (should (equal (car commands)
                     '("osascript" "-e" "on run argv"
                       "-e" "display notification (item 2 of argv) with title (item 1 of argv)"
                       "-e" "end run" "buf \" & x" "say \"hi\""))))))

(provide 'agent-monitor-notify-test)
;;; agent-monitor-notify-test.el ends here
