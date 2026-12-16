;;; agent-monitor.el --- Dashboard for AI coding agents in vterm and ghostel  -*- lexical-binding: t; -*-

;; Author: agent-monitor contributors
;; Version: 0.2.0
;; Package-Requires: ((emacs "27.1") (vterm "0.0.1"))
;; Keywords: processes, terminals, tools
;; URL: https://github.com/irixjp/emacs-agent-monitor

;;; Commentary:
;; Provides a dashboard buffer to monitor the AI coding agents (Claude
;; Code, Codex, and Antigravity CLI) running in Emacs vterm or ghostel
;; buffers.  Shows each session's state, working directory, model, last
;; prompt, and what it is doing, jumps to its terminal buffer, resumes past
;; sessions, and starts new ones.
;;
;; Usage: M-x agent-monitor

;;; Code:

(require 'agent-monitor-data)
(require 'agent-monitor-notify)
(require 'agent-monitor-claude)
(require 'agent-monitor-codex)
(require 'agent-monitor-agy)
(require 'agent-monitor-dashboard)
(require 'agent-monitor-resume)
(require 'agent-monitor-launch)

(defgroup agent-monitor nil
  "Dashboard for AI coding agents in vterm and ghostel."
  :group 'tools
  :prefix "agent-monitor-")

(defcustom agent-monitor-refresh-interval 30
  "Seconds between scans for agents started or ended in terminal buffers.
Status changes reported over OSC 7501 are shown at once regardless."
  :type 'integer
  :group 'agent-monitor)

(defcustom agent-monitor-osc-enable t
  "When non-nil, `agent-monitor' turns on `agent-monitor-osc-mode'.
Claude Code and agy probe for OSC 7501 support only at startup, so a
session started in vterm before the mode is on shows RUNNING.  Turn the
mode on in your init file to cover every session.  ghostel answers the
probe itself, so its sessions report either way."
  :type 'boolean
  :group 'agent-monitor)

;;;###autoload
(defun agent-monitor ()
  "Open the agent-monitor dashboard."
  (interactive)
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
