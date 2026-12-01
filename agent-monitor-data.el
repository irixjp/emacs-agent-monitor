;;; agent-monitor-data.el --- Data collection for agent-monitor  -*- lexical-binding: t; -*-

;;; Commentary:
;; Common data layer: session struct, provider registry, process-tree
;; walking, vterm buffer matching, and async collect with generation
;; control to prevent stale results and process accumulation.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'agent-monitor-osc)

(cl-defstruct agent-monitor-session
  type
  pid
  session-id
  cwd
  name
  status
  started-at
  updated-at
  vterm-buffer
  shell-pid
  title
  last-prompt
  model
  mode
  ;; Filled from OSC 7501 reports (see `agent-monitor-data-apply-osc').
  activity
  blocked-kind
  children
  state-since
  ;; Where status came from: "osc", "agents", "hook", "title", or nil.
  status-source
  ;; What the agent last said when it finished a turn.
  last-reply)

;;; --- Provider registry ---

(defvar agent-monitor-providers nil
  "List of registered provider plists.
Each plist has keys :name :get-sessions-async :enrich :detail.")

(defun agent-monitor-register-provider (provider)
  "Register PROVIDER (a plist with :name :get-sessions-async :enrich :detail)."
  (agent-monitor-unregister-provider (plist-get provider :name))
  (push provider agent-monitor-providers))

(defun agent-monitor-unregister-provider (name)
  "Remove the provider named NAME from the registry."
  (setq agent-monitor-providers
        (cl-remove-if (lambda (p) (equal (plist-get p :name) name))
                      agent-monitor-providers)))

(defun agent-monitor-data--find-provider (type)
  "Find the provider plist for TYPE."
  (cl-find-if (lambda (p) (equal (plist-get p :name) type))
              agent-monitor-providers))

;;; --- Process tree & vterm matching ---

(defun agent-monitor-data--get-ppid-table ()
  "Return a hash table mapping PID -> PPID from `ps'."
  (let ((table (make-hash-table :test 'equal)))
    (with-temp-buffer
      (call-process "ps" nil t nil "-eo" "pid,ppid")
      (goto-char (point-min))
      (forward-line 1)
      (while (not (eobp))
        (when (looking-at "\\s-*\\([0-9]+\\)\\s-+\\([0-9]+\\)")
          (puthash (string-to-number (match-string 1))
                   (string-to-number (match-string 2))
                   table))
        (forward-line 1)))
    table))

(defun agent-monitor-data--get-vterm-buffers ()
  "Return a hash table mapping shell-PID -> vterm buffer."
  (let ((table (make-hash-table :test 'equal)))
    (dolist (buf (buffer-list))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (and (eq major-mode 'vterm-mode)
                     (boundp 'vterm--process)
                     vterm--process
                     (process-live-p vterm--process))
            (puthash (process-id vterm--process) buf table)))))
    table))

;;; --- Last window that showed an agent's vterm buffer ---

(defvar-local agent-monitor-data--last-window nil
  "Window that most recently showed this agent's vterm buffer.")

(defun agent-monitor-data--on-window-buffer (window)
  "Remember WINDOW if it shows the current buffer.
Run buffer-locally from `window-buffer-change-functions', which also
calls it for windows the buffer was just removed from; skip those."
  (when (eq (window-buffer window) (current-buffer))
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

(defun agent-monitor-data--find-vterm-buffer (agent-pid ppid-table vterm-table)
  "Walk PPID chain from AGENT-PID to find a matching vterm buffer."
  (let ((pid agent-pid)
        (max-depth 5)
        (depth 0)
        result)
    (while (and pid (not result) (< depth max-depth))
      (let ((ppid (gethash pid ppid-table)))
        (when ppid
          (let ((buf (gethash ppid vterm-table)))
            (when buf
              (setq result buf))))
        (setq pid ppid)
        (cl-incf depth)))
    result))

;;; --- Async collect with generation control ---

(defvar agent-monitor-data--collect-generation 0
  "Monotonically increasing counter.
Incremented on each collect-async call.  Sentinels check their
captured generation against this value and discard stale results.")

(defvar agent-monitor-data--collect-processes nil
  "List of currently running async discovery processes.
Killed when a new collect-async starts.")

(defun agent-monitor-data--kill-pending ()
  "Kill all pending collection processes and their buffers."
  (dolist (proc agent-monitor-data--collect-processes)
    (when (process-live-p proc)
      (delete-process proc))
    (let ((buf (process-buffer proc)))
      (when (and buf (buffer-live-p buf))
        (kill-buffer buf))))
  (setq agent-monitor-data--collect-processes nil))

(defun agent-monitor-data--collect-async (callback)
  "Collect sessions from all providers asynchronously.
Call CALLBACK with the session list when all providers finish.
If a previous collection is still running, kill it first.
Stale results from killed processes are discarded via generation check."
  (agent-monitor-data--kill-pending)
  (cl-incf agent-monitor-data--collect-generation)
  (let* ((my-gen agent-monitor-data--collect-generation)
         (providers agent-monitor-providers)
         (pending (length providers))
         (all-results nil))
    (if (zerop pending)
        (funcall callback nil)
      (dolist (provider providers)
        (let ((async-fn (plist-get provider :get-sessions-async))
              (type (plist-get provider :name)))
          (let ((proc
                 (funcall async-fn
                          (lambda (agents)
                            (when (= my-gen agent-monitor-data--collect-generation)
                              (push (cons type agents) all-results)
                              (cl-decf pending)
                              (when (zerop pending)
                                (agent-monitor-data--finalize
                                 all-results my-gen callback)))))))
            (cond
             ((processp proc) (push proc agent-monitor-data--collect-processes))
             ((listp proc)
              (dolist (p proc)
                (when (processp p)
                  (push p agent-monitor-data--collect-processes)))))))))))

(defun agent-monitor-data--finalize (all-results my-gen callback)
  "Build sessions from ALL-RESULTS and call CALLBACK.
MY-GEN is checked against the current generation to discard stale data."
  (when (= my-gen agent-monitor-data--collect-generation)
    (let* ((ppid-table (agent-monitor-data--get-ppid-table))
           (vterm-table (agent-monitor-data--get-vterm-buffers))
           sessions)
      (dolist (pair all-results)
        (let* ((type (car pair))
               (agents (cdr pair))
               (provider (agent-monitor-data--find-provider type))
               (enrich-fn (and provider (plist-get provider :enrich))))
          (dolist (agent (or agents nil))
            (let* ((pid (alist-get 'pid agent))
                   (session (make-agent-monitor-session
                             :type type
                             :pid pid
                             :session-id (alist-get 'sessionId agent)
                             :cwd (alist-get 'cwd agent)
                             :name (or (alist-get 'name agent) "")
                             :status (or (alist-get 'status agent) "unknown")
                             :started-at (alist-get 'startedAt agent)
                             :updated-at (alist-get 'updatedAt agent)
                             :status-source (alist-get 'statusSource agent)
                             :vterm-buffer (agent-monitor-data--find-vterm-buffer
                                            pid ppid-table vterm-table))))
              (when enrich-fn
                ;; A single provider's enrich function throwing (e.g. on
                ;; unexpected data from its own data source) must not
                ;; abort collection for every other session.
                (condition-case err
                    (funcall enrich-fn session)
                  (error
                   (message "agent-monitor: %s enrich failed for %s: %s"
                            type (agent-monitor-session-cwd session)
                            (error-message-string err)))))
              (agent-monitor-data-apply-osc session)
              (let ((buf (agent-monitor-session-vterm-buffer session)))
                (when buf (agent-monitor-data--track-windows buf)))
              (push session sessions)))))
      (setq agent-monitor-data--collect-processes nil)
      (funcall callback (nreverse sessions)))))

;;; --- OSC 7501 overlay ---

(defconst agent-monitor-data--osc-apps
  '(("claude" . "claude-code") ("codex" . "codex"))
  "Provider type -> the `app' its agent reports over OSC 7501.")

(defun agent-monitor-data-osc-status (state)
  "Map an OSC 7501 STATE to a dashboard status string."
  (pcase state
    ("working" "busy")
    ("blocked" "waiting")
    ("done" "done")
    ("idle" "idle")
    ("error" "error")
    (_ "running")))

(defun agent-monitor-data-provider-activity (session)
  "Return SESSION's activity from its provider's :activity function, or nil."
  (let* ((provider (agent-monitor-data--find-provider (agent-monitor-session-type session)))
         (fn (and provider (plist-get provider :activity))))
    (when fn
      (condition-case nil
          (funcall fn session)
        (error nil)))))

(defun agent-monitor-data-has-activity-source-p (session)
  "Return non-nil if SESSION's provider supplies activity of its own."
  (let ((provider (agent-monitor-data--find-provider (agent-monitor-session-type session))))
    (and provider (plist-get provider :activity) t)))

(defun agent-monitor-data-apply-osc (session)
  "Overlay the OSC 7501 report of SESSION's vterm buffer onto SESSION.
Applied only when the reporting app matches the provider, so a buffer
that switched agents, or a crashed agent that never cleared its record,
cannot leak a stale state.  Safe to call repeatedly."
  (let* ((buf (agent-monitor-session-vterm-buffer session))
         (app (cdr (assoc (agent-monitor-session-type session) agent-monitor-data--osc-apps)))
         (root (and app (agent-monitor-osc-state buf))))
    (cond
     ((and root (equal (plist-get root :app) app))
      (setf (agent-monitor-session-status session)
            (agent-monitor-data-osc-status (plist-get root :state))
            (agent-monitor-session-blocked-kind session) (plist-get root :kind)
            (agent-monitor-session-state-since session) (plist-get root :since)
            (agent-monitor-session-children session) (agent-monitor-osc-children buf)
            (agent-monitor-session-status-source session) "osc")
      ;; Agents that report no message (Codex) may have a provider source.
      (setf (agent-monitor-session-activity session)
            (or (plist-get root :msg)
                (and (member (agent-monitor-session-status session) '("busy" "waiting"))
                     (agent-monitor-data-provider-activity session)))))
     ;; The record was cleared (agent exiting) since the last collection.
     ((equal (agent-monitor-session-status-source session) "osc")
      (setf (agent-monitor-session-status session) "running"
            (agent-monitor-session-activity session) nil
            (agent-monitor-session-blocked-kind session) nil
            (agent-monitor-session-state-since session) nil
            (agent-monitor-session-children session) nil
            (agent-monitor-session-status-source session) nil)))))

(defun agent-monitor-data-reenrich (session)
  "Re-read SESSION's provider data, then overlay its OSC 7501 report.
Used when a session reaches DONE so its last reply shows without waiting
for the next collection.  Enrich may reset status from other sources,
so the OSC overlay is applied again afterwards."
  (let* ((provider (agent-monitor-data--find-provider (agent-monitor-session-type session)))
         (enrich-fn (and provider (plist-get provider :enrich))))
    (when enrich-fn
      (condition-case err
          (funcall enrich-fn session)
        (error
         (message "agent-monitor: %s re-enrich failed: %s"
                  (agent-monitor-session-type session) (error-message-string err)))))
    (agent-monitor-data-apply-osc session)))

;;; --- Detail dispatch ---

(defun agent-monitor-data--get-detail (session)
  "Return detail string for SESSION by dispatching to its provider."
  (let* ((type (agent-monitor-session-type session))
         (provider (agent-monitor-data--find-provider type))
         (detail-fn (and provider (plist-get provider :detail))))
    (concat
     (format "Status source: %s\n"
             (or (agent-monitor-session-status-source session) "none"))
     (if detail-fn
         (funcall detail-fn session)
       (format "No detail available for provider: %s" type))
     (let ((reply (agent-monitor-session-last-reply session)))
       (if (and reply (not (string-empty-p reply)))
           (concat "\n--- Last Reply ---\n\n" reply "\n")
         "")))))

(provide 'agent-monitor-data)
;;; agent-monitor-data.el ends here
