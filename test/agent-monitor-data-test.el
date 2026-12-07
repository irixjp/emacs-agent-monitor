;;; agent-monitor-data-test.el --- Tests for finding and filling in agents  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-data-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'agent-monitor)

;;; --- Finding agents in vterm ---

(ert-deftest agent-monitor-data-test-agents-in-vterm ()
  (let* ((output (concat
                  "    1     0 /sbin/launchd\n"
                  "  100     1 /bin/zsh\n"
                  "  200   100 claude\n"
                  ;; A claude started by claude is a helper of the first.
                  "  201   200 claude --print x\n"
                  "  300     1 /bin/zsh\n"
                  ;; npm wrapper: node runs the native codex binary.
                  "  310   300 node /usr/local/bin/codex\n"
                  "  311   310 /opt/codex/bin/codex\n"
                  "  312   311 /opt/codex/bin/codex app-server\n"
                  ;; Outside vterm (another terminal).
                  "  400     1 claude\n"
                  ;; Not an agent, even with the word in its arguments.
                  "  500   100 grep claude\n"))
         (parsed (agent-monitor-data--parse-ps output))
         (vterm-table (make-hash-table :test 'eql)))
    (puthash 100 'buf-a vterm-table)
    (puthash 300 'buf-b vterm-table)
    (should (equal (gethash 311 (car parsed)) 310))
    (should (equal (agent-monitor-data--agents-in-vterm (car parsed) (cdr parsed) vterm-table)
                   '((200 "claude" buf-a) (311 "codex" buf-b))))))

(ert-deftest agent-monitor-data-test-parse-lsof ()
  (should (equal (sort (agent-monitor-data--parse-lsof
                        "p200\nfcwd\nn/w/a\np311\nfcwd\nn/w/b c\n")
                       (lambda (a b) (< (car a) (car b))))
                 '((200 . "/w/a") (311 . "/w/b c"))))
  ;; Warnings mixed in from stderr are ignored.
  (should (equal (agent-monitor-data--parse-lsof
                  "lsof: WARNING: can't stat()\np7\nfcwd\nn/x\n")
                 '((7 . "/x")))))

;;; --- Claude session file and transcript ---

(defun agent-monitor-data-test--write (file text)
  "Write TEXT to FILE, creating its directory."
  (make-directory (file-name-directory file) t)
  (with-temp-file file (insert text)))

(ert-deftest agent-monitor-data-test-claude-enrich ()
  (let* ((dir (make-temp-file "claude-config" t))
         (agent-monitor-claude-config-dirs (list dir))
         (agent-monitor-claude--enrich-cache (make-hash-table :test 'equal))
         (cwd "/w/proj.x")
         (session (make-agent-monitor-session :type "claude" :pid 4242
                                              :cwd "/from/lsof" :name "lsof")))
    (unwind-protect
        (progn
          (agent-monitor-data-test--write
           (expand-file-name "sessions/4242.json" dir)
           (format "{\"pid\":4242,\"sessionId\":\"s1\",\"cwd\":\"%s\",\"name\":\"proj-x\",\"status\":\"idle\"}" cwd))
          ;; Before the first prompt there is no transcript: id, cwd, and
          ;; name come from the session file only.
          (agent-monitor-claude-enrich session)
          (should (equal (agent-monitor-session-session-id session) "s1"))
          (should (equal (agent-monitor-session-cwd session) cwd))
          (should (equal (agent-monitor-session-name session) "proj-x"))
          (should-not (agent-monitor-session-title session))
          ;; The first prompt creates the transcript.
          (agent-monitor-data-test--write
           (agent-monitor-claude--transcript-path cwd "s1")
           (concat "{\"type\":\"permission-mode\",\"permissionMode\":\"auto\"}\n"
                   "{\"type\":\"user\",\"message\":{\"content\":\"直して\"}}\n"
                   "{\"type\":\"ai-title\",\"aiTitle\":\"修正\"}\n"
                   "{\"type\":\"assistant\",\"message\":{\"model\":\"m1\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"直しました\"}]}}\n"))
          (agent-monitor-claude-enrich session)
          (should (equal (agent-monitor-session-title session) "修正"))
          (should (equal (agent-monitor-session-last-prompt session) "直して"))
          (should (equal (agent-monitor-session-model session) "m1"))
          (should (equal (agent-monitor-session-last-reply session) "直しました"))
          ;; A file of another pid (reused number) is not used.
          (let ((other (make-agent-monitor-session :type "claude" :pid 5555)))
            (agent-monitor-data-test--write
             (expand-file-name "sessions/5555.json" dir)
             "{\"pid\":4242,\"sessionId\":\"s1\",\"cwd\":\"/w\"}")
            (agent-monitor-claude-enrich other)
            (should-not (agent-monitor-session-session-id other))))
      (delete-directory dir t))))

(ert-deftest agent-monitor-data-test-make-sessions ()
  (let ((buf (generate-new-buffer "*vt-make*")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-data--enrich) #'ignore))
          (let ((s (car (agent-monitor-data--make-sessions
                         (list (list 311 "codex" buf)) '((311 . "/w/my-proj/"))))))
            (should (equal (agent-monitor-session-name s) "my-proj"))
            (should (equal (agent-monitor-session-cwd s) "/w/my-proj/"))
            ;; No OSC 7501 report yet.
            (should (equal (agent-monitor-session-status s) "running"))
            (should-not (agent-monitor-session-reported s))
            (should (eq (agent-monitor-session-vterm-buffer s) buf))))
      (kill-buffer buf))))

;;; --- Re-reading on status changes ---

(ert-deftest agent-monitor-data-test-osc-redraw-reenriches-on-change ()
  (let ((vt (generate-new-buffer "*vt-osc*"))
        (dash (get-buffer-create "*agent-monitor*"))
        (calls 0)
        (scheduled 0))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-data--enrich)
                   (lambda (_s) (cl-incf calls)))
                  ((symbol-function 'agent-monitor-dashboard--schedule-recheck)
                   (lambda (_s) (cl-incf scheduled))))
          (let ((session (make-agent-monitor-session :type "claude" :pid 1
                                                     :status "running" :vterm-buffer vt)))
            (with-current-buffer dash
              (agent-monitor-dashboard-mode)
              (setq agent-monitor-dashboard--sessions (list session)))
            (with-current-buffer vt
              (agent-monitor-osc--apply-report '(:id nil :state "working" :app "claude-code")))
            (agent-monitor-dashboard--osc-redraw)
            (should (equal (agent-monitor-session-status session) "busy"))
            (should (= calls 1))
            (should (= scheduled 1))
            ;; Only the message changed: no re-read.
            (with-current-buffer vt
              (agent-monitor-osc--apply-report
               '(:id nil :state "working" :app "claude-code" :msg "Writing a.el")))
            (agent-monitor-dashboard--osc-redraw)
            (should (equal (agent-monitor-session-activity session) "Writing a.el"))
            (should (= calls 1))
            (with-current-buffer vt
              (agent-monitor-osc--apply-report '(:id nil :state "done" :app "claude-code")))
            (agent-monitor-dashboard--osc-redraw)
            (should (equal (agent-monitor-session-status session) "done"))
            (should (= calls 2))))
      (kill-buffer vt)
      (kill-buffer dash))))

(ert-deftest agent-monitor-data-test-apply-osc-progress ()
  (let ((vt (generate-new-buffer "*vt-progress*")))
    (unwind-protect
        (let ((session (make-agent-monitor-session :type "claude" :pid 1
                                                   :status "running" :vterm-buffer vt)))
          (with-current-buffer vt
            (agent-monitor-osc--apply-report
             '(:id nil :state "working" :app "claude-code" :progress 40)))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-progress session) 40))
          ;; A change of the percentage alone is a change to redraw.
          (with-current-buffer vt
            (should (agent-monitor-osc--apply-report
                     '(:id nil :state "working" :app "claude-code" :progress 60))))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-progress session) 60))
          ;; ASKING keeps it; a report without one clears it.
          (with-current-buffer vt
            (agent-monitor-osc--apply-report
             '(:id nil :state "blocked" :kind "permission" :app "claude-code" :progress 60)))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-progress session) 60))
          (with-current-buffer vt
            (agent-monitor-osc--apply-report '(:id nil :state "done" :app "claude-code")))
          (agent-monitor-data-apply-osc session)
          (should-not (agent-monitor-session-progress session))
          ;; A report from another app does not apply.
          (with-current-buffer vt
            (agent-monitor-osc--apply-report
             '(:id nil :state "working" :app "codex" :progress 10)))
          (agent-monitor-data-apply-osc session)
          (should-not (agent-monitor-session-progress session)))
      (kill-buffer vt))))

(ert-deftest agent-monitor-data-test-recheck-redraws-on-new-data ()
  (let ((dash (get-buffer-create "*agent-monitor*"))
        (session (make-agent-monitor-session :type "claude" :pid 1 :status "running"
                                             :name "proj" :cwd "/w")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-data--enrich)
                   (lambda (s) (setf (agent-monitor-session-title s) "late title"))))
          (with-current-buffer dash
            (agent-monitor-dashboard-mode)
            (setq agent-monitor-dashboard--sessions (list session))
            (agent-monitor-dashboard--render agent-monitor-dashboard--sessions)
            (should-not (string-match-p "late title" (buffer-string))))
          (agent-monitor-dashboard--recheck session)
          (with-current-buffer dash
            (should (string-match-p "claude: late title" (buffer-string))))
          ;; A session no longer shown is left alone.
          (let ((gone (make-agent-monitor-session :type "claude" :pid 2)))
            (agent-monitor-dashboard--recheck gone)
            (should-not (agent-monitor-session-title gone))))
      (kill-buffer dash))))

(provide 'agent-monitor-data-test)
;;; agent-monitor-data-test.el ends here
