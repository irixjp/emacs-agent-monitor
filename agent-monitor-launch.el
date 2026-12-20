;;; agent-monitor-launch.el --- Start a new agent session in a terminal  -*- lexical-binding: t; -*-

;;; Commentary:
;; `agent-monitor-launch' asks for a directory and for one of the
;; commands in `agent-monitor-launch-commands', then opens a new terminal
;; (vterm or ghostel, see `agent-monitor-resume-terminal') in that
;; directory and types the command into its shell.  The directory is
;; read with `consult-dir' when that package is installed, and with
;; `read-directory-name' otherwise.  The directories sessions were
;; started in are remembered in `agent-monitor-launch-directory-history'
;; and offered first by `consult-dir', newest first.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'agent-monitor-resume)

(defvar consult-dir-default-command)
(defvar consult-dir-sources)
(declare-function consult-dir "consult-dir")

(defcustom agent-monitor-launch-commands nil
  "Commands `agent-monitor-launch' offers to run in a new terminal.
Each is typed into the shell, so a shell alias such as
\"claude-personal\" works.  When nil, the commands of
`agent-monitor-resume-commands' are offered."
  :type '(repeat string)
  :group 'agent-monitor)

(defcustom agent-monitor-launch-recent-directories 10
  "How many directories `agent-monitor-launch' remembers and offers first."
  :type 'integer
  :group 'agent-monitor)

(defvar agent-monitor-launch-directory-history nil
  "Directories `agent-monitor-launch' started sessions in, newest first.
With `consult-dir' they are offered first, above its own sources.  To
keep them across Emacs sessions, add this variable to
`savehist-additional-variables'.")

(defun agent-monitor-launch--remember (directory)
  "Make DIRECTORY the newest of `agent-monitor-launch-directory-history'."
  (let* ((dir (abbreviate-file-name
               (file-name-as-directory (expand-file-name directory))))
         (history (cons dir (delete dir agent-monitor-launch-directory-history)))
         (tail (nthcdr (max 0 (1- agent-monitor-launch-recent-directories))
                       history)))
    (when tail (setcdr tail nil))
    (setq agent-monitor-launch-directory-history
          (and (> agent-monitor-launch-recent-directories 0) history))))

(defun agent-monitor-launch--recent-directories ()
  "Return the remembered directories that still exist, newest first.
A remote directory is not checked, so that listing opens no connection."
  (cl-remove-if-not (lambda (dir)
                      (and (stringp dir)
                           (or (file-remote-p dir) (file-directory-p dir))))
                    agent-monitor-launch-directory-history))

(defvar agent-monitor-launch--source-recent
  (list :name "Recent launches"
        :narrow ?x
        :category 'file
        :face 'consult-file
        :items #'agent-monitor-launch--recent-directories)
  "`consult-dir' source of the directories sessions were started in.")

(defun agent-monitor-launch--commands ()
  "Return the commands to offer, in the configured order."
  (delete-dups (copy-sequence
                (or agent-monitor-launch-commands
                    (mapcar #'cdr agent-monitor-resume-commands)))))

(defun agent-monitor-launch--read-directory ()
  "Read a directory to start a session in and return its absolute name.
Uses `consult-dir' when it is installed, so its sources (bookmarks,
projects, recent directories) are offered, below the directories of
`agent-monitor-launch-directory-history'; `read-directory-name'
otherwise.  Return nil when nothing usable was chosen."
  (let ((dir (if (require 'consult-dir nil t)
                 (let* ((chosen nil)
                        (consult-dir-sources
                         (cons 'agent-monitor-launch--source-recent
                               consult-dir-sources))
                        ;; `consult-dir' calls this in the chosen directory.
                        (consult-dir-default-command
                         (lambda ()
                           (interactive)
                           (setq chosen default-directory))))
                   (consult-dir)
                   chosen)
               (read-directory-name "Launch in directory: " nil nil t))))
    (and (stringp dir)
         (not (string-empty-p dir))
         (file-name-as-directory (expand-file-name dir)))))

(defun agent-monitor-launch--read-command (dir commands)
  "Read one of COMMANDS to run in DIR, keeping their order."
  (completing-read (format "Run in %s: " (abbreviate-file-name dir))
                   (lambda (string pred action)
                     (if (eq action 'metadata)
                         '(metadata (display-sort-function . identity)
                                    (cycle-sort-function . identity))
                       (complete-with-action action commands string pred)))
                   nil t))

;;;###autoload
(defun agent-monitor-launch (directory command)
  "Open a new terminal in DIRECTORY and run COMMAND there.
Interactively, read DIRECTORY (with `consult-dir' when installed) and
pick COMMAND from `agent-monitor-launch-commands'.  The terminal is the
one `agent-monitor-resume-terminal' names.
DIRECTORY becomes the newest of `agent-monitor-launch-directory-history',
so it is offered first next time."
  (interactive
   (let ((commands (agent-monitor-launch--commands)))
     (unless commands
       (user-error "No commands to run (see `agent-monitor-launch-commands')"))
     (let ((dir (agent-monitor-launch--read-directory)))
       (unless dir
         (user-error "No directory selected"))
       (list dir (agent-monitor-launch--read-command dir commands)))))
  (unless (and (stringp command) (not (string-empty-p command)))
    (user-error "No command selected"))
  (unless (file-directory-p directory)
    (user-error "No such directory: %s" directory))
  (agent-monitor-resume--run-in-terminal directory command)
  (agent-monitor-launch--remember directory)
  (message "Running in %s: %s" (abbreviate-file-name directory) command))

(provide 'agent-monitor-launch)
;;; agent-monitor-launch.el ends here
