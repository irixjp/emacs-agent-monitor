;;; agent-monitor-agy-test.el --- Tests for the agy provider  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-agy-test.el -f ert-run-tests-batch-and-exit
;; Needs sqlite3 on PATH.

;;; Code:

(require 'ert)
(require 'agent-monitor)

(defun agent-monitor-agy-test--utc (epoch)
  "Return EPOCH as agy writes times in conversation_summaries.db."
  (format-time-string "%Y-%m-%d %H:%M:%S.123456+00:00" epoch t))

(defun agent-monitor-agy-test--make-dir (dir rows history)
  "Create an agy data dir in DIR.
ROWS are (ID TITLE PREVIEW EPOCH CWD NESTING [INPUT-EPOCH]) for
conversation_summaries.db, where INPUT-EPOCH (the last prompt) defaults
to EPOCH.  The DB is left in WAL mode with no -wal/-shm files like after agy exits.
HISTORY is a list of alists written to history.jsonl."
  (make-directory dir t)
  (let ((db (expand-file-name "conversation_summaries.db" dir))
        (sql (concat
              "PRAGMA journal_mode=WAL;"
              "CREATE TABLE conversation_summaries (conversation_id TEXT,"
              " title TEXT NOT NULL DEFAULT '', preview TEXT NOT NULL DEFAULT '',"
              " last_modified_time DATETIME NOT NULL, workspace_uris TEXT NOT NULL,"
              " parent_conversation_id TEXT NOT NULL DEFAULT '',"
              " nesting_depth INTEGER NOT NULL DEFAULT 0,"
              " last_user_input_time DATETIME NOT NULL, PRIMARY KEY (conversation_id));"
              (mapconcat
               (lambda (r)
                 (format "INSERT INTO conversation_summaries VALUES ('%s','%s','%s','%s','[\"file://%s\"]','%s',%d,'%s');"
                         (nth 0 r) (nth 1 r) (nth 2 r)
                         (agent-monitor-agy-test--utc (nth 3 r))
                         (replace-regexp-in-string " " "%20" (nth 4 r))
                         (if (> (nth 5 r) 0) "parent" "")
                         (nth 5 r)
                         (agent-monitor-agy-test--utc (or (nth 6 r) (nth 3 r)))))
               rows "")
              "PRAGMA wal_checkpoint(TRUNCATE);")))
    (should (zerop (call-process "sqlite3" nil nil nil db sql)))
    (dolist (suffix '("-wal" "-shm"))
      (when (file-exists-p (concat db suffix))
        (delete-file (concat db suffix)))))
  (with-temp-file (expand-file-name "history.jsonl" dir)
    (dolist (h history)
      (insert (json-encode h) "\n")))
  dir)

(defun agent-monitor-agy-test--history (text epoch cwd &optional id slash)
  "Return a history.jsonl entry for TEXT typed at EPOCH in CWD."
  (append `((display . ,text) (timestamp . ,(* 1000 epoch)) (workspace . ,cwd))
          (when id `((conversationId . ,id)))
          (when slash '((type . "slash_command")))))

;;; --- Finding agy ---

(ert-deftest agent-monitor-agy-test-agent-type ()
  (should (equal (agent-monitor-data--agent-type "agy") "agy"))
  (should (equal (agent-monitor-data--agent-type "/Users/x/.local/bin/agy --resume abc") "agy"))
  (should (equal (agent-monitor-data--agent-type "agy -i hello") "agy"))
  ;; Print mode runs once without the terminal interface: not a session.
  (should-not (agent-monitor-data--agent-type "agy --print=hello --output-format stream-json"))
  (should-not (agent-monitor-data--agent-type "agy -p hello"))
  (should-not (agent-monitor-data--agent-type "agy --prompt hello"))
  ;; The flags of other agents are left alone.
  (should (equal (agent-monitor-data--agent-type "claude -p hello") "claude")))

(ert-deftest agent-monitor-agy-test-apply-osc ()
  (let ((buf (generate-new-buffer "agy-osc"))
        (session (make-agent-monitor-session :type "agy" :pid 1)))
    (unwind-protect
        (progn
          (setf (agent-monitor-session-vterm-buffer session) buf)
          (with-current-buffer buf
            (setq agent-monitor-osc--root
                  (list :state "blocked" :kind "auth" :app "antigravity"
                        :msg "Sign in required" :since 1.0)))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-status session) "waiting"))
          (should (equal (agent-monitor-session-blocked-kind session) "auth"))
          (should (equal (agent-monitor-session-activity session) "Sign in required"))
          ;; A report from another agent in the same buffer does not apply.
          (with-current-buffer buf
            (setq agent-monitor-osc--root
                  (list :state "working" :app "claude-code" :since 2.0)))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-status session) "running")))
      (kill-buffer buf))))

;;; --- Conversation and prompts ---

(ert-deftest agent-monitor-agy-test-enrich ()
  (let* ((root (make-temp-file "agy-dirs" t))
         (cwd "/work/a b")
         (start 1800000000)
         (dir (agent-monitor-agy-test--make-dir
               (expand-file-name "agy" root)
               `(("old" "Old talk" "old first" ,(- start 3600) ,cwd 0)
                 ("new" "New talk" "new first" ,(+ start 60) ,cwd 0)
                 ("sub" "Subagent" "sub first" ,(+ start 90) ,cwd 1)
                 ("other" "Other dir" "other" ,(+ start 120) "/elsewhere" 0))
               (list (agent-monitor-agy-test--history "old prompt" (- start 3500) cwd "old")
                     ;; The first prompt has no id yet.
                     (agent-monitor-agy-test--history "first prompt" (+ start 10) cwd)
                     (agent-monitor-agy-test--history "second prompt" (+ start 30) cwd "new")
                     (agent-monitor-agy-test--history "/model" (+ start 40) cwd "new" t)
                     (agent-monitor-agy-test--history "elsewhere" (+ start 50) "/elsewhere" "other"))))
         (agent-monitor-agy-dirs (list dir))
         (agent-monitor-agy--enrich-cache (make-hash-table :test 'eql))
         (session (make-agent-monitor-session :type "agy" :pid 4242 :cwd cwd)))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-agy--process-start)
                   (lambda (_pid) (float start))))
          (agent-monitor-agy-enrich session)
          (should (equal (agent-monitor-session-session-id session) "new"))
          (should (equal (agent-monitor-session-title session) "New talk"))
          (should (equal (agent-monitor-session-last-prompt session) "second prompt"))
          (should (equal (agent-monitor-agy--prompts (list dir) "new" cwd start)
                         '("second prompt" "first prompt")))
          (let ((detail (agent-monitor-agy-detail session)))
            (should (string-match-p "Session: new" detail))
            (should (string-match-p ">> first prompt\n\n>> second prompt" detail))))
      (delete-directory root t))))

(ert-deftest agent-monitor-agy-test-enrich-before-first-prompt ()
  ;; A conversation from an earlier agy in the same directory is not shown.
  (let* ((root (make-temp-file "agy-dirs" t))
         (cwd "/work/a")
         (start 1800000000)
         (dir (agent-monitor-agy-test--make-dir
               (expand-file-name "agy" root)
               `(("old" "Old talk" "old first" ,(- start 3600) ,cwd 0))
               (list (agent-monitor-agy-test--history "old prompt" (- start 3500) cwd "old"))))
         (agent-monitor-agy-dirs (list dir))
         (agent-monitor-agy--enrich-cache (make-hash-table :test 'eql))
         (session (make-agent-monitor-session :type "agy" :pid 4243 :cwd cwd)))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-agy--process-start)
                   (lambda (_pid) (float start))))
          (agent-monitor-agy-enrich session)
          (should-not (agent-monitor-session-session-id session))
          (should-not (agent-monitor-session-title session))
          (should-not (agent-monitor-session-last-prompt session)))
      (delete-directory root t))))

;;; --- Resume ---

(ert-deftest agent-monitor-agy-test-resume-sessions ()
  (let* ((root (make-temp-file "agy-dirs" t))
         (now (float-time))
         (dir (agent-monitor-agy-test--make-dir
               (expand-file-name "agy" root)
               `(("titled" "A title" "first" ,(floor (- now 100)) "/work/a" 0)
                 ("untitled" "" "first words" ,(floor (- now 200)) "/work/b" 0)
                 ;; Print mode: never in history.jsonl.
                 ("printed" "" "agy-request run" ,(floor (- now 50)) "/tmp/x" 0)
                 ;; One prompt, logged before the conversation had an id.
                 ("single" "Single" "only" ,(floor (- now 150)) "/work/c" 0 ,(floor (- now 160)))
                 ("ancient" "Too old" "x" ,(floor (- now (* 90 86400))) "/work/a" 0))
               (list (agent-monitor-agy-test--history "hello" (floor (- now 90)) "/work/a" "titled")
                     (agent-monitor-agy-test--history "last words" (floor (- now 210)) "/work/b" "untitled")
                     (agent-monitor-agy-test--history "/quit" (floor (- now 205)) "/work/b" "untitled" t)
                     (agent-monitor-agy-test--history "x" (floor (- now (* 90 86400))) "/work/a" "ancient")
                     (agent-monitor-agy-test--history "only" (- now 160) "/work/c")
                     ;; A prompt without an id at another time is not "printed".
                     (agent-monitor-agy-test--history "stray" (- now 1000) "/tmp/x"))))
         (agent-monitor-claude-config-dirs nil)
         (agent-monitor-codex-homes nil)
         (agent-monitor-agy-dirs (list dir))
         (agent-monitor-resume-commands (list (cons dir "agy-work")))
         (agent-monitor-resume-days 30)
         (agent-monitor-dashboard--sessions nil))
    (unwind-protect
        (let ((sessions (agent-monitor-resume--sessions)))
          (should (equal (mapcar (lambda (s) (plist-get s :id)) sessions)
                         '("titled" "single" "untitled")))
          (should (equal (plist-get (nth 0 sessions) :label) "A title"))
          (should (equal (plist-get (nth 0 sessions) :cwd) "/work/a"))
          (should (equal (plist-get (nth 2 sessions) :label) "last words"))
          (should (equal (agent-monitor-resume--command (nth 0 sessions))
                         "agy-work --resume titled")))
      (delete-directory root t))))

(ert-deftest agent-monitor-agy-test-utc-offset ()
  ;; A time written with an offset is read as the instant it names.
  (let* ((root (make-temp-file "agy-dirs" t))
         (dir (expand-file-name "agy" root))
         (agent-monitor-agy-dirs (list dir)))
    (unwind-protect
        (progn
          (agent-monitor-agy-test--make-dir dir nil nil)
          (should (zerop (call-process
                          "sqlite3" nil nil nil
                          (expand-file-name "conversation_summaries.db" dir)
                          "INSERT INTO conversation_summaries VALUES ('tz','T','p','2026-12-07 22:00:00.5+09:00','[\"file:///w\"]','',0,'2026-12-07 22:00:00+09:00');")))
          (dolist (suffix '("-wal" "-shm"))
            (let ((f (expand-file-name (concat "conversation_summaries.db" suffix) dir)))
              (when (file-exists-p f) (delete-file f))))
          (let ((epoch (float-time (encode-time (list 0 0 13 7 12 2026 nil nil t)))))
            (should (equal (mapcar (lambda (c) (plist-get c :time))
                                   (agent-monitor-agy--conversations dir (- epoch 10)))
                           (list (floor epoch))))
            (should-not (agent-monitor-agy--conversations dir (+ epoch 10)))))
      (delete-directory root t))))

(ert-deftest agent-monitor-agy-test-account ()
  (should (equal (agent-monitor-resume--account "~/.gemini/antigravity-cli") "default")))

(provide 'agent-monitor-agy-test)
;;; agent-monitor-agy-test.el ends here
