;;; agent-monitor-resume-test.el --- Tests for agent-monitor-resume  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-resume-test.el -f ert-run-tests-batch-and-exit
;; Needs sqlite3 on PATH.

;;; Code:

(require 'ert)
(require 'agent-monitor)
(require 'agent-monitor-claude)
(require 'agent-monitor-codex)
(require 'agent-monitor-resume)

(defun agent-monitor-resume-test--history-line (sid cwd ms text)
  (json-encode `((display . ,text) (pastedContents . ,(make-hash-table))
                 (timestamp . ,ms) (project . ,cwd) (sessionId . ,sid))))

(defun agent-monitor-resume-test--transcript (dir cwd sid)
  "Create an (empty) transcript for SID under Claude config DIR."
  (let ((file (let ((agent-monitor-claude-config-dirs (list dir)))
                (agent-monitor-claude--transcript-path cwd sid))))
    (make-directory (file-name-directory file) t)
    (write-region "" nil file)))

(ert-deftest agent-monitor-resume-test-account-and-command ()
  (should (equal (agent-monitor-resume--account "~/.claude_redhat_vertex") "redhat_vertex"))
  (should (equal (agent-monitor-resume--account "~/.codex_personal/") "personal"))
  (should (equal (agent-monitor-resume--account "~/.claude") "default"))
  (let ((agent-monitor-resume-commands '(("~/.claude_personal" . "claude-personal")
                                    ("~/.codex_redhat/" . "codex-redhat"))))
    (should (equal (agent-monitor-resume--command-for
                    (expand-file-name "~/.claude_personal/"))
                   "claude-personal"))
    (should (equal (agent-monitor-resume--command-for "~/.codex_redhat") "codex-redhat"))
    (should-not (agent-monitor-resume--command-for "~/.claude_other"))
    (should (equal (agent-monitor-resume--command
                    '(:agent "claude" :dir "~/.claude_personal" :id "abc-1"))
                   "claude-personal --resume abc-1"))
    (should (equal (agent-monitor-resume--command
                    '(:agent "codex" :dir "~/.codex_redhat" :id "019c"))
                   "codex-redhat resume 019c"))))

(ert-deftest agent-monitor-resume-test-claude-sessions ()
  (let* ((dir (make-temp-file "claude-cfg" t))
         (now-ms (* 1000 (floor (float-time))))
         (old-ms (- now-ms (* 1000 86400 40))))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "history.jsonl" dir)
            (insert (agent-monitor-resume-test--history-line "s1" "/w/a" (- now-ms 5000) "最初の依頼") "\n"
                    (agent-monitor-resume-test--history-line "s1" "/w/a" (- now-ms 4000) "二つ目の依頼") "\n"
                    (agent-monitor-resume-test--history-line "s1" "/w/a" (- now-ms 3000) "/exit") "\n"
                    (agent-monitor-resume-test--history-line "s2" "/w/b" (- now-ms 1000) "別の作業") "\n"
                    (agent-monitor-resume-test--history-line "s3" "/w/c" old-ms "古い作業") "\n"
                    (agent-monitor-resume-test--history-line "s4" "/w/d" (- now-ms 500) "履歴なし") "\n"
                    "not json\n"))
          (dolist (s '(("s1" . "/w/a") ("s2" . "/w/b") ("s3" . "/w/c")))
            (agent-monitor-resume-test--transcript dir (cdr s) (car s)))
          (let* ((since (- (float-time) (* 86400 30)))
                 (sessions (agent-monitor-resume--claude-sessions dir since))
                 (s1 (cl-find "s1" sessions :key (lambda (s) (plist-get s :id)) :test #'equal)))
            ;; s3 is too old; s4 has no transcript left to resume.
            (should (equal (sort (mapcar (lambda (s) (plist-get s :id)) sessions) #'string<)
                           '("s1" "s2")))
            ;; Label is the last prompt that is not a slash command; time is the latest.
            (should (equal (plist-get s1 :label) "二つ目の依頼"))
            (should (= (plist-get s1 :time) (/ (- now-ms 3000) 1000.0)))
            (should (equal (plist-get s1 :cwd) "/w/a"))))
      (delete-directory dir t))))

(ert-deftest agent-monitor-resume-test-codex-sessions-and-order ()
  (let* ((root (make-temp-file "resume" t))
         (home (expand-file-name ".codex_work" root))
         (claude (expand-file-name ".claude_work" root))
         (now (floor (float-time)))
         (db (expand-file-name "state_5.sqlite" home)))
    (unwind-protect
        (progn
          (make-directory home t)
          (should (zerop (call-process
                          "sqlite3" nil nil nil db
                          (concat "CREATE TABLE threads (id TEXT, cwd TEXT, updated_at INTEGER, name TEXT, title TEXT, source TEXT, archived INTEGER);"
                                  (format "INSERT INTO threads VALUES ('t-cli','/w/x',%d,NULL,'対話の作業','cli',0);" (- now 100))
                                  (format "INSERT INTO threads VALUES ('t-exec','/w/x',%d,NULL,'exec run','exec',0);" (- now 50))
                                  (format "INSERT INTO threads VALUES ('t-old','/w/x',%d,NULL,'old','cli',0);" (- now (* 86400 60)))))))
          (make-directory claude t)
          (with-temp-file (expand-file-name "history.jsonl" claude)
            (insert (agent-monitor-resume-test--history-line "c1" "/w/y" (* 1000 (- now 10)) "最新") "\n"))
          (agent-monitor-resume-test--transcript claude "/w/y" "c1")
          (let* ((agent-monitor-enabled-providers '(claude codex))
                 (agent-monitor-claude-config-dirs (list claude))
                 (agent-monitor-codex-homes (list home))
                 (agent-monitor-resume-commands `((,claude . "claude-work") (,home . "codex-work")))
                 (sessions (agent-monitor-resume--sessions)))
            ;; Newest first; only the cli thread within the period.
            (should (equal (mapcar (lambda (s) (plist-get s :id)) sessions) '("c1" "t-cli")))
            (should (equal (plist-get (cadr sessions) :label) "対話の作業"))
            ;; A directory with no resume command is not listed.
            (let ((agent-monitor-resume-commands `((,home . "codex-work"))))
              (should (equal (mapcar (lambda (s) (plist-get s :id)) (agent-monitor-resume--sessions))
                             '("t-cli"))))))
      (delete-directory root t))))

(ert-deftest agent-monitor-resume-test-running-session ()
  (let* ((buf (generate-new-buffer " *vt*"))
         (agent-monitor-dashboard--sessions
          (list (make-agent-monitor-session :type "claude" :session-id "s1" :vterm-buffer buf))))
    (unwind-protect
        (progn
          (should (eq (agent-monitor-resume--running-buffer '(:agent "claude" :id "s1")) buf))
          (should-not (agent-monitor-resume--running-buffer '(:agent "codex" :id "s1")))
          (should (string-match-p "(running)"
                                  (agent-monitor-resume--candidate
                                   (list :agent "claude" :id "s1" :dir "~/.claude_personal"
                                         :cwd "/w/a" :time (float-time) :label "x")))))
      (kill-buffer buf))))

(ert-deftest agent-monitor-resume-test-shorten-path-keeps-project ()
  (should (equal (agent-monitor-resume--shorten-path "/w/a" 28) "/w/a"))
  (let ((short (agent-monitor-resume--shorten-path "/Users/x/Dropbox/home/src/coding-agent" 20)))
    (should (<= (string-width short) 20))
    (should (string-prefix-p "…" short))
    (should (string-suffix-p "coding-agent" short))))

(provide 'agent-monitor-resume-test)
;;; agent-monitor-resume-test.el ends here
