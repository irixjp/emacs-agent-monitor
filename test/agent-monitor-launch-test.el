;;; agent-monitor-launch-test.el --- Tests for agent-monitor-launch  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-launch-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'agent-monitor)
(require 'agent-monitor-launch)

(defvar consult-dir-default-command)
(defvar consult-dir-sources)

(ert-deftest agent-monitor-launch-test-commands ()
  ;; Without its own list, the resume commands are offered, once each.
  (let ((agent-monitor-launch-commands nil)
        (agent-monitor-resume-commands '(("~/.claude_a" . "claude-a")
                                         ("~/.codex_a" . "codex-a")
                                         ("~/.claude_b" . "claude-a"))))
    (should (equal (agent-monitor-launch--commands) '("claude-a" "codex-a"))))
  ;; Its own list wins, in its order.
  (let ((agent-monitor-launch-commands '("codex-b" "agy" "codex-b"))
        (agent-monitor-resume-commands '(("~/.claude_a" . "claude-a"))))
    (should (equal (agent-monitor-launch--commands) '("codex-b" "agy")))
    (should (equal agent-monitor-launch-commands '("codex-b" "agy" "codex-b")))))

(ert-deftest agent-monitor-launch-test-read-directory-consult-dir ()
  ;; With consult-dir, the directory it calls its command in is returned.
  ;; `let'-binding `features' does not reach `require' in Emacs 31, so
  ;; provide the feature and take it back afterwards.
  (provide 'consult-dir)
  (unwind-protect
      (let ((consult-dir-default-command #'ignore)
            (consult-dir-sources nil))
        (cl-letf (((symbol-function 'consult-dir)
                   (lambda ()
                     (let ((default-directory "~/work/proj"))
                       (call-interactively consult-dir-default-command)))))
          (should (equal (agent-monitor-launch--read-directory)
                         (file-name-as-directory (expand-file-name "~/work/proj")))))
        ;; Its value is left as it was.
        (should (eq consult-dir-default-command #'ignore))
        ;; Nothing chosen (e.g. a candidate that is not a directory).
        (cl-letf (((symbol-function 'consult-dir)
                   (lambda ()
                     (let ((default-directory nil))
                       (call-interactively consult-dir-default-command)))))
          (should-not (agent-monitor-launch--read-directory))))
    (setq features (delq 'consult-dir features))))

(ert-deftest agent-monitor-launch-test-read-directory-fallback ()
  ;; `emacs -Q' does not have consult-dir on its `load-path'.
  (let ((load-path (cl-remove-if (lambda (d) (string-match-p "consult-dir" d))
                                 load-path)))
    (cl-letf (((symbol-function 'read-directory-name)
               (lambda (&rest _) "/tmp/x")))
      (should (equal (agent-monitor-launch--read-directory) "/tmp/x/")))))

(ert-deftest agent-monitor-launch-test-interactive ()
  (let ((dir (make-temp-file "agent-monitor-launch" t))
        (agent-monitor-launch-commands '("claude-personal" "codex-personal"))
        (agent-monitor-launch-directory-history nil)
        ran prompt)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-launch--read-directory)
                   (lambda () (file-name-as-directory dir)))
                  ((symbol-function 'completing-read)
                   (lambda (p table &rest _)
                     (setq prompt p)
                     (should (equal (all-completions "" table) agent-monitor-launch-commands))
                     "codex-personal"))
                  ((symbol-function 'agent-monitor-resume--run-in-terminal)
                   (lambda (d c) (setq ran (list d c)))))
          (call-interactively #'agent-monitor-launch)
          (should (equal ran (list (file-name-as-directory dir) "codex-personal")))
          (should (string-match-p "\\`Run in " prompt)))
      (delete-directory dir t))))

(ert-deftest agent-monitor-launch-test-errors ()
  (let ((agent-monitor-launch-commands nil)
        (agent-monitor-resume-commands nil))
    (should-error (call-interactively #'agent-monitor-launch) :type 'user-error))
  (let ((agent-monitor-launch-commands '("claude")))
    (cl-letf (((symbol-function 'agent-monitor-launch--read-directory) #'ignore))
      (should-error (call-interactively #'agent-monitor-launch) :type 'user-error)))
  (cl-letf (((symbol-function 'agent-monitor-resume--run-in-terminal)
             (lambda (&rest _) (error "Should not run"))))
    (should-error (agent-monitor-launch "/nonexistent/agent-monitor/" "claude")
                  :type 'user-error)
    (should-error (agent-monitor-launch temporary-file-directory "") :type 'user-error)))

(ert-deftest agent-monitor-launch-test-directory-history ()
  ;; A launched directory becomes the newest entry, abbreviated, with a
  ;; trailing slash and only once; the oldest ones are dropped.
  (let* ((dir (file-name-as-directory (make-temp-file "agent-monitor-launch" t)))
         (name (abbreviate-file-name dir))
         (agent-monitor-launch-directory-history (list "/older/a/" "/older/b/"))
         (agent-monitor-launch-recent-directories 3))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-resume--run-in-terminal) #'ignore))
          (agent-monitor-launch dir "claude-a")
          (should (equal agent-monitor-launch-directory-history
                         (list name "/older/a/" "/older/b/")))
          (agent-monitor-launch--remember "/newer/c")
          (should (equal agent-monitor-launch-directory-history
                         (list "/newer/c/" name "/older/a/")))
          (agent-monitor-launch (directory-file-name dir) "claude-a")
          (should (equal agent-monitor-launch-directory-history
                         (list name "/newer/c/" "/older/a/")))
          ;; Only directories that still exist are offered.
          (should (equal (agent-monitor-launch--recent-directories) (list name)))
          ;; A failed launch is not remembered.
          (should-error (agent-monitor-launch "/nonexistent/agent-monitor/" "claude-a")
                        :type 'user-error)
          (should (equal (car agent-monitor-launch-directory-history) name))
          (let ((agent-monitor-launch-recent-directories 0))
            (agent-monitor-launch--remember dir)
            (should-not agent-monitor-launch-directory-history)))
      (delete-directory dir t))))

(ert-deftest agent-monitor-launch-test-recent-source-first ()
  ;; `consult-dir' is given the remembered directories as its first
  ;; source, only while the directory is read.
  (let ((consult-dir-default-command #'ignore)
        (consult-dir-sources '(some-source))
        seen)
    (provide 'consult-dir)
    (unwind-protect
        (cl-letf (((symbol-function 'consult-dir)
                   (lambda () (setq seen consult-dir-sources))))
          (agent-monitor-launch--read-directory)
          (should (equal seen '(agent-monitor-launch--source-recent some-source)))
          (should (equal consult-dir-sources '(some-source)))
          (should (eq (plist-get agent-monitor-launch--source-recent :category) 'file))
          (should (eq (plist-get agent-monitor-launch--source-recent :items)
                      #'agent-monitor-launch--recent-directories)))
      (setq features (delq 'consult-dir features)))))

(ert-deftest agent-monitor-launch-test-run-in-terminal ()
  ;; The terminal opens in DIR, and the command is typed into it later.
  (let ((buf (generate-new-buffer "agent-monitor-launch-term"))
        opened-in sent)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-resume--open-terminal)
                   (lambda () (setq opened-in default-directory) buf))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat fn) (funcall fn)))
                  ((symbol-function 'agent-monitor-data-send)
                   (lambda (b text) (setq sent (list b text)))))
          (should (eq (agent-monitor-resume--run-in-terminal "/tmp/proj" "claude-a") buf))
          (should (equal opened-in "/tmp/proj/"))
          (should (equal sent (list buf "claude-a"))))
      (kill-buffer buf))))

(ert-deftest agent-monitor-launch-test-dashboard-key ()
  (should (eq (lookup-key agent-monitor-dashboard-mode-map (kbd "x"))
              #'agent-monitor-launch)))

;;; agent-monitor-launch-test.el ends here
