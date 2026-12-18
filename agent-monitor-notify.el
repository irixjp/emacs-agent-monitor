;;; agent-monitor-notify.el --- Notifications and unread marks for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Follows the state each terminal buffer's agent reports over OSC 7501
;; (see agent-monitor-osc.el) and acts on its changes:
;;
;; - A state that needs the user (blocked, done, error) entered while
;;   the buffer is not being looked at marks the buffer unread, and
;;   after `agent-monitor-notify-delay' seconds, if the state still
;;   holds, sends a notification through `agent-monitor-notify-function'.
;; - The mark goes once the buffer is looked at, a key is pressed in it,
;;   or the state changes again.
;; - `agent-monitor-notify-watch' calls a function at the next change of
;;   state, for commands that check the agent took what was sent.
;;
;; Everything is kept in buffer-local variables of the terminal buffer;
;; the hooks added there are buffer-local too.  The only shared hook is
;; this package's own `agent-monitor-osc-change-functions'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'agent-monitor-osc)

(declare-function notifications-notify "notifications")
(defvar ghostel-program-status-functions)

(defgroup agent-monitor-notify nil
  "Notifications and unread marks for agent-monitor."
  :group 'agent-monitor
  :prefix "agent-monitor-notify-")

(defcustom agent-monitor-notify-function #'agent-monitor-notify-default
  "Function that shows a notification, or nil for none.
It is called with TITLE and BODY, strings, and the agent's terminal
buffer current.  The default uses osascript on macOS, D-Bus
notifications where Emacs has D-Bus, and `message' otherwise."
  :type '(choice (const :tag "Default" agent-monitor-notify-default)
                 (const :tag "Echo area" agent-monitor-notify-message)
                 (const :tag "None" nil)
                 function)
  :group 'agent-monitor-notify)

(defcustom agent-monitor-notify-states '("blocked" "done" "error")
  "OSC 7501 states whose start sends a notification."
  :type '(set (const :tag "ASKING" "blocked")
              (const :tag "DONE" "done")
              (const :tag "ERROR" "error"))
  :group 'agent-monitor-notify)

(defcustom agent-monitor-notify-delay 1.0
  "Seconds a state must hold before its notification is sent.
A state left sooner, as when a permission is granted on its own right
away, sends none."
  :type 'number
  :group 'agent-monitor-notify)

(defconst agent-monitor-notify--attention-states '("blocked" "done" "error")
  "States that mark a buffer unread when entered unseen.")

(defconst agent-monitor-notify--cooldown 5
  "Seconds after a notification in which the same buffer sends no other.")

(defvar agent-monitor-notify-change-functions nil
  "Abnormal hook run with a terminal buffer whose unread mark changed.")

(defvar-local agent-monitor-notify--state nil
  "OSC 7501 state of the root record when last seen by this file.")

(defvar-local agent-monitor-notify--unread nil
  "Non-nil when the current state was entered unseen and not seen since.")

(defvar-local agent-monitor-notify--timer nil
  "Timer that sends the notification for the current state.")

(defvar-local agent-monitor-notify--last-time nil
  "Time of the last notification sent for this buffer.")

(defvar-local agent-monitor-notify--tracked nil
  "Non-nil once the hooks that clear the unread mark are added.")

(defvar-local agent-monitor-notify--watchers nil
  "List of (PREDICATE CALLBACK TIMER) waiting for a change of state.")

;;; --- Seen and unread ---

(defun agent-monitor-notify--seen-p (buffer)
  "Return non-nil if BUFFER is the buffer being looked at.
That is, BUFFER is in the selected window of a frame that has focus, or
whose focus Emacs cannot tell, as ghostel decides it."
  (cl-some (lambda (win)
             (let ((frame (window-frame win)))
               (and (memq (frame-focus-state frame) '(t unknown))
                    (eq win (frame-selected-window frame)))))
           (get-buffer-window-list buffer nil t)))

(defun agent-monitor-notify-unread-p (buffer)
  "Return non-nil if BUFFER's agent entered its state unseen."
  (and (buffer-live-p buffer)
       (buffer-local-value 'agent-monitor-notify--unread buffer)))

(defun agent-monitor-notify-mark-read (buffer)
  "Clear BUFFER's unread mark, as if it had been looked at."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (agent-monitor-notify--set-unread nil))))

(defun agent-monitor-notify--set-unread (value)
  "Set the current buffer's unread mark to VALUE; announce a change."
  (unless (eq (not value) (not agent-monitor-notify--unread))
    (setq agent-monitor-notify--unread value)
    (run-hook-with-args 'agent-monitor-notify-change-functions (current-buffer))))

(defun agent-monitor-notify--on-window (_window)
  "Clear the unread mark once the current buffer is looked at.
Run buffer-locally from the window change functions."
  (when (and agent-monitor-notify--unread
             (agent-monitor-notify--seen-p (current-buffer)))
    (agent-monitor-notify--set-unread nil)))

(defun agent-monitor-notify--on-command ()
  "Clear the unread mark after a command run in the current buffer.
Run buffer-locally from `post-command-hook'."
  (when agent-monitor-notify--unread
    (agent-monitor-notify--set-unread nil)))

(defun agent-monitor-notify--track ()
  "Add, once, the buffer-local hooks that clear the current buffer's mark."
  (unless agent-monitor-notify--tracked
    (setq agent-monitor-notify--tracked t)
    (add-hook 'window-buffer-change-functions #'agent-monitor-notify--on-window nil t)
    (add-hook 'window-selection-change-functions #'agent-monitor-notify--on-window nil t)
    (add-hook 'post-command-hook #'agent-monitor-notify--on-command nil t)))

;;; --- Notifications ---

(defun agent-monitor-notify-message (title body)
  "Show TITLE and BODY in the echo area."
  (message "%s: %s" title body))

(defun agent-monitor-notify-default (title body)
  "Show TITLE and BODY as a desktop notification, else in the echo area.
On macOS osascript runs asynchronously; TITLE and BODY are passed as
its arguments, never put into the script.  A batch Emacs only prints
them."
  (cond
   (noninteractive (agent-monitor-notify-message title body))
   ((and (eq system-type 'darwin) (executable-find "osascript"))
    (make-process
     :name "agent-monitor-notify"
     :command (list "osascript"
                    "-e" "on run argv"
                    "-e" "display notification (item 2 of argv) with title (item 1 of argv)"
                    "-e" "end run"
                    title body)
     :buffer nil
     :noquery t
     :connection-type 'pipe
     :sentinel #'ignore))
   ((and (featurep 'dbusbind) (require 'notifications nil t))
    (notifications-notify :title title :body body))
   (t (agent-monitor-notify-message title body))))

(defun agent-monitor-notify--ghostel-notifies-p (buffer)
  "Return non-nil if ghostel itself notifies for BUFFER's status changes.
Then agent-monitor sends none, so a change is not announced twice."
  (and (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'ghostel-mode)
       (boundp 'ghostel-program-status-functions)
       (with-current-buffer buffer
         (or (memq 'ghostel-status-notify ghostel-program-status-functions)
             (and (memq t ghostel-program-status-functions)
                  (memq 'ghostel-status-notify
                        (default-value 'ghostel-program-status-functions)))))))

(defun agent-monitor-notify--body (root)
  "Return the notification text for the root record ROOT."
  (let* ((state (plist-get root :state))
         (kind (plist-get root :kind))
         (msg (plist-get root :msg))
         (word (pcase state
                 ("blocked" (if kind (format "ASKING (%s)" kind) "ASKING"))
                 ("done" "DONE")
                 ("error" "ERROR")
                 (_ (upcase state)))))
    (if msg (concat word ": " msg) word)))

(defun agent-monitor-notify--fire (buffer state)
  "Notify about BUFFER's STATE if it still holds and is still unseen."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq agent-monitor-notify--timer nil)
      (let ((root (agent-monitor-osc-state buffer)))
        (cond
         ((not (and agent-monitor-notify--unread
                    (equal (plist-get root :state) state))))
         ((agent-monitor-notify--seen-p buffer)
          (agent-monitor-notify--set-unread nil))
         ((and agent-monitor-notify-function
               (< (+ (or agent-monitor-notify--last-time 0) agent-monitor-notify--cooldown)
                  (float-time))
               (not (agent-monitor-notify--ghostel-notifies-p buffer)))
          (setq agent-monitor-notify--last-time (float-time))
          (condition-case err
              (funcall agent-monitor-notify-function
                       (buffer-name buffer) (agent-monitor-notify--body root))
            (error
             (message "agent-monitor-notify: %s" (error-message-string err))))))))))

;;; --- Watching for the next change of state ---

(defun agent-monitor-notify-watch (buffer timeout predicate callback)
  "Call CALLBACK once BUFFER's agent enters a state PREDICATE accepts.
PREDICATE and CALLBACK are called with the new OSC 7501 state, a string
or nil.  Without such a change within TIMEOUT seconds, CALLBACK is
called with the symbol `timeout' instead."
  (with-current-buffer buffer
    (let ((watcher (list predicate callback nil)))
      (setf (nth 2 watcher)
            (run-at-time timeout nil #'agent-monitor-notify--watch-timeout
                         buffer watcher))
      (push watcher agent-monitor-notify--watchers))))

(defun agent-monitor-notify--watch-timeout (buffer watcher)
  "Give up WATCHER of BUFFER: call its callback with `timeout'."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (memq watcher agent-monitor-notify--watchers)
        (setq agent-monitor-notify--watchers (delq watcher agent-monitor-notify--watchers))
        (funcall (nth 1 watcher) 'timeout)))))

(defun agent-monitor-notify--run-watchers (state)
  "Call the watchers of the current buffer whose predicate accepts STATE."
  (dolist (watcher agent-monitor-notify--watchers)
    (when (funcall (nth 0 watcher) state)
      (setq agent-monitor-notify--watchers (delq watcher agent-monitor-notify--watchers))
      (cancel-timer (nth 2 watcher))
      (condition-case err
          (funcall (nth 1 watcher) state)
        (error
         (message "agent-monitor-notify: %s" (error-message-string err)))))))

;;; --- Following changes of state ---

(defun agent-monitor-notify--on-change (buffer)
  "Act on a change in the OSC 7501 records of terminal BUFFER.
A member of `agent-monitor-osc-change-functions', so it runs in vterm's
process filter: it only compares states and starts timers."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((root (agent-monitor-osc-state buffer))
             (state (plist-get root :state)))
        (unless (equal state agent-monitor-notify--state)
          (setq agent-monitor-notify--state state)
          (when (timerp agent-monitor-notify--timer)
            (cancel-timer agent-monitor-notify--timer)
            (setq agent-monitor-notify--timer nil))
          ;; Only an agent names its app; a ConEmu progress report in
          ;; ghostel, for one, does not.
          (if (and (plist-get root :app)
                   (member state agent-monitor-notify--attention-states)
                   (not (agent-monitor-notify--seen-p buffer)))
              (progn
                (agent-monitor-notify--track)
                (agent-monitor-notify--set-unread t)
                (when (member state agent-monitor-notify-states)
                  (setq agent-monitor-notify--timer
                        (run-at-time agent-monitor-notify-delay nil
                                     #'agent-monitor-notify--fire buffer state))))
            (agent-monitor-notify--set-unread nil))
          (agent-monitor-notify--run-watchers state))))))

(add-hook 'agent-monitor-osc-change-functions #'agent-monitor-notify--on-change)

(provide 'agent-monitor-notify)
;;; agent-monitor-notify.el ends here
