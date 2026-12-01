;;; agent-monitor.el --- Dashboard for AI coding agents in vterm  -*- lexical-binding: t; -*-

;; Author: agent-monitor contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (vterm "0.0.1"))
;; Keywords: processes, terminals, tools
;; URL: https://github.com/irixjp/emacs-agent-monitor

;;; Commentary:
;; Provides a dashboard buffer to monitor AI coding agents (Claude Code,
;; Codex, Cursor and OpenCode) running in Emacs vterm buffers.  Shows each
;; session's state, title, model and last prompt, jumps to its vterm
;; buffer, and resumes past sessions.
;;
;; Usage: M-x agent-monitor

;;; Code:

(require 'agent-monitor-data)
(require 'agent-monitor-dashboard)
(require 'agent-monitor-resume)

(defgroup agent-monitor nil
  "Dashboard for Claude Code instances in vterm."
  :group 'tools
  :prefix "agent-monitor-")

(defcustom agent-monitor-enabled-providers '(claude)
  "List of providers to enable.
Available providers: claude, codex, cursor, opencode."
  :type '(repeat (choice (const claude) (const codex) (const cursor) (const opencode)))
  :group 'agent-monitor)

(defcustom agent-monitor-refresh-interval 30
  "Refresh interval in seconds for the dashboard."
  :type 'integer
  :group 'agent-monitor)

(defcustom agent-monitor-osc-enable t
  "When non-nil, `agent-monitor' turns on `agent-monitor-osc-mode'.
Claude Code probes for OSC 7501 support only at startup, so sessions
started before the mode is on keep using hooks and titles.  Turn the
mode on in your init file to cover every session."
  :type 'boolean
  :group 'agent-monitor)

(defun agent-monitor--load-providers ()
  "Load provider modules listed in `agent-monitor-enabled-providers'."
  (dolist (provider agent-monitor-enabled-providers)
    (require (intern (format "agent-monitor-%s" provider)))))

;;;###autoload
(defun agent-monitor ()
  "Open the agent-monitor dashboard."
  (interactive)
  (agent-monitor--load-providers)
  (when (and agent-monitor-osc-enable (not agent-monitor-osc-mode))
    (agent-monitor-osc-mode 1))
  (let ((buf (get-buffer-create "*agent-monitor*")))
    (with-current-buffer buf
      (unless (eq major-mode 'agent-monitor-dashboard-mode)
        (agent-monitor-dashboard-mode))
      (agent-monitor-dashboard--start-timer agent-monitor-refresh-interval))
    (switch-to-buffer buf)))

(provide 'agent-monitor)
;;; agent-monitor.el ends here
