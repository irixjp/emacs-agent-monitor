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

(ert-deftest agent-monitor-data-test-apply-osc-title-vterm ()
  (let ((vt (generate-new-buffer "*vt-title*")))
    (unwind-protect
        (let ((session (make-agent-monitor-session :type "agy" :pid 1 :status "running"
                                                   :vterm-buffer vt
                                                   :title "from the database")))
          (with-current-buffer vt
            (agent-monitor-osc--apply-report
             (cdr (agent-monitor-osc-parse-body
                   (concat "state=working:app=antigravity:title="
                           (base64-encode-string "Print Integers"))))))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-title session) "Print Integers"))
          ;; The record keeps the title through a report without one.
          (with-current-buffer vt
            (agent-monitor-osc--apply-report '(:id nil :state "idle" :app "antigravity")))
          (setf (agent-monitor-session-title session) "from the database")
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-title session) "Print Integers")))
      (kill-buffer vt))))

(ert-deftest agent-monitor-data-test-apply-osc-agy-reply-vterm ()
  (let ((vt (generate-new-buffer "*vt-agy-reply*")))
    (unwind-protect
        (let ((session (make-agent-monitor-session :type "agy" :pid 1 :status "running"
                                                   :vterm-buffer vt)))
          (with-current-buffer vt
            (agent-monitor-osc--apply-report
             (cdr (agent-monitor-osc-parse-body
                   (concat "state=done:app=antigravity:msg="
                           (base64-encode-string "ok"))))))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-last-reply session) "ok"))
          (should-not (agent-monitor-session-activity session))
          ;; Kept through the idle report that follows.
          (with-current-buffer vt
            (agent-monitor-osc--apply-report '(:id nil :state "idle" :app "antigravity")))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-last-reply session) "ok"))
          ;; A done without a message has no reply.
          (with-current-buffer vt
            (agent-monitor-osc--apply-report '(:id nil :state "done" :app "antigravity")))
          (agent-monitor-data-apply-osc session)
          (should-not (agent-monitor-session-last-reply session)))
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

;;; --- Reply history ---

(defun agent-monitor-data-test--claude-line (type text &rest extra)
  "Return a fictional Claude transcript line of TYPE saying TEXT.
EXTRA is a plist: :stop for the stop reason, :sidechain, :tool, :meta,
:time for the timestamp."
  (json-serialize
   `((type . ,type)
     ,@(and (plist-get extra :time) `((timestamp . ,(plist-get extra :time))))
     ,@(and (plist-get extra :sidechain) '((isSidechain . t)))
     ,@(and (plist-get extra :meta) '((isMeta . t)))
     ,@(and (plist-get extra :tool) '((toolUseResult . ((ok . t)))))
     (message . ((role . ,type)
                 ,@(and (plist-get extra :stop) `((stop_reason . ,(plist-get extra :stop))))
                 (content . ,(vector `((type . "text") (text . ,text)))))))))

(defmacro agent-monitor-data-test--with-file (var lines &rest body)
  "Run BODY with VAR bound to a temporary file of LINES."
  (declare (indent 2))
  `(let ((,var (make-temp-file "am-history" nil ".jsonl")))
     (unwind-protect
         (progn
           (let ((coding-system-for-write 'utf-8-unix))
             (with-temp-file ,var
               (insert (mapconcat #'identity ,lines "\n") "\n")))
           ,@body)
       (delete-file ,var))))

(defconst agent-monitor-data-test--claude-transcript
  (list (agent-monitor-data-test--claude-line "user" "最初の依頼")
        (agent-monitor-data-test--claude-line "assistant" "調べます" :stop "tool_use")
        (agent-monitor-data-test--claude-line "user" "tool output" :tool t)
        (agent-monitor-data-test--claude-line "assistant" "最初の答え" :stop "end_turn")
        (agent-monitor-data-test--claude-line "user" "reminder" :meta t)
        (agent-monitor-data-test--claude-line "user" "二つ目の依頼")
        (agent-monitor-data-test--claude-line "assistant" "サブ" :stop "end_turn" :sidechain t)
        (agent-monitor-data-test--claude-line "assistant" (make-string 300 ?長) :stop "end_turn")
        (agent-monitor-data-test--claude-line "user" "三つ目の依頼"))
  "A fictional transcript: two finished turns, and a third just asked.")

(ert-deftest agent-monitor-data-test-history-turns ()
  ;; Small chunks, so turns, and a prompt, lie across chunk borders, and
  ;; one line is longer than a chunk.
  (dolist (chunk '(64 200 1000000))
    (agent-monitor-data-test--with-file file agent-monitor-data-test--claude-transcript
      (let* ((agent-monitor-data-history-chunk chunk)
             (h (agent-monitor-data-make-history
                 file #'agent-monitor-claude--history-event)))
        ;; The turn just asked is the newest, with nothing written yet.
        (should (equal (agent-monitor-data-history-turn h 0)
                       '("三つ目の依頼")))
        (should (equal (agent-monitor-data-history-turn h 1)
                       (cons "二つ目の依頼" (make-string 300 ?長))))
        (should (equal (agent-monitor-data-history-turn h 2)
                       (cons "最初の依頼" "最初の答え")))
        (should-not (agent-monitor-data-history-turn h 3))
        (should (= (agent-monitor-history-offset h) 0))))))

(ert-deftest agent-monitor-data-test-history-turn-under-way ()
  ;; The newest turn is the one under way, its reply the last text
  ;; written in it, even across tool calls.
  (dolist (chunk '(64 1000000))
    (agent-monitor-data-test--with-file file
        (list (agent-monitor-data-test--claude-line "user" "前の依頼")
              (agent-monitor-data-test--claude-line "assistant" "前の答え" :stop "end_turn")
              (agent-monitor-data-test--claude-line "user" "直して")
              (agent-monitor-data-test--claude-line "assistant" "調べます" :stop "tool_use")
              (agent-monitor-data-test--claude-tool-line "Bash")
              (agent-monitor-data-test--claude-line "assistant" "原因が分かりました" :stop "tool_use")
              (agent-monitor-data-test--claude-tool-line "Bash")
              (agent-monitor-data-test--claude-line "user" "tool output" :tool t))
      (let* ((agent-monitor-data-history-chunk chunk)
             (h (agent-monitor-data-make-history
                 file #'agent-monitor-claude--history-event)))
        (should (equal (agent-monitor-data-history-turn h 0)
                       '("直して" . "原因が分かりました")))
        (should (equal (agent-monitor-data-history-turn h 1)
                       '("前の依頼" . "前の答え")))
        (should-not (agent-monitor-data-history-turn h 2))))))

(ert-deftest agent-monitor-data-test-history-times ()
  ;; Each prompt and reply keeps the time of its line.
  (agent-monitor-data-test--with-file file
      (list (agent-monitor-data-test--claude-line
             "user" "直して" :time "2026-12-09T02:44:27.233Z")
            (agent-monitor-data-test--claude-line
             "assistant" "直しました" :stop "end_turn" :time "2026-12-09T02:50:00.000Z")
            (agent-monitor-data-test--claude-line "user" "次も"))
    (let* ((h (agent-monitor-data-make-history
               file #'agent-monitor-claude--history-event))
           (turn (agent-monitor-data-history-turn h 1)))
      (should (equal (agent-monitor-data-text-time (cdr turn))
                     (parse-iso8601-time-string "2026-12-09T02:50:00Z")))
      (should (equal (agent-monitor-data-text-time (car turn))
                     (parse-iso8601-time-string "2026-12-09T02:44:27.233Z")))
      ;; A line without a time.
      (should-not (agent-monitor-data-text-time
                   (car (agent-monitor-data-history-turn h 0))))))
  (let ((event (agent-monitor-codex--history-event
                (json-serialize '((timestamp . "2026-12-09T02:44:27Z")
                                  (type . "event_msg")
                                  (payload . ((type . "task_complete")
                                              (last_agent_message . "済み"))))))))
    (should (equal event '(reply . "済み")))
    (should (equal (agent-monitor-data-text-time (cdr event))
                   (parse-iso8601-time-string "2026-12-09T02:44:27Z")))))

(ert-deftest agent-monitor-data-test-history-interrupt-and-command ()
  ;; An interrupted turn ends with what was written so far; a local
  ;; command and its output make no turn.
  (agent-monitor-data-test--with-file file
      (list (agent-monitor-data-test--claude-line "user" "直して")
            (agent-monitor-data-test--claude-line "assistant" "途中まで" :stop "tool_use")
            (agent-monitor-data-test--claude-tool-line "Bash")
            (agent-monitor-data-test--claude-line "user" "[Request interrupted by user for tool use]")
            (agent-monitor-data-test--claude-line "user" "やめて")
            (agent-monitor-data-test--claude-line "assistant" "やめました" :stop "end_turn")
            (agent-monitor-data-test--claude-line
             "user" "<command-name>/model</command-name>")
            (agent-monitor-data-test--claude-line
             "user" "<local-command-stdout>Set model</local-command-stdout>"))
    (let ((h (agent-monitor-data-make-history
              file #'agent-monitor-claude--history-event)))
      (should (equal (agent-monitor-data-history-turn h 0) '("やめて" . "やめました")))
      (should (equal (agent-monitor-data-history-turn h 1) '("直して" . "途中まで")))
      (should-not (agent-monitor-data-history-turn h 2)))))

(defun agent-monitor-data-test--claude-tool-line (name)
  "Return a fictional Claude transcript line calling the tool NAME."
  (json-serialize
   `((type . "assistant")
     (message . ((role . "assistant")
                 (stop_reason . "tool_use")
                 (content . ,(vector `((type . "tool_use") (id . "t1") (name . ,name)
                                       (input . ((questions . [((question . "q1"))
                                                               ((question . "q2"))])))))))))))

(defun agent-monitor-data-test--claude-answer-line (answers)
  "Return a fictional Claude line answering AskUserQuestion with ANSWERS.
ANSWERS is an alist of (QUESTION-SYMBOL . ANSWER)."
  (json-serialize
   `((type . "user")
     (toolUseResult . ((questions . [((question . "q"))])
                       (answers . ,answers)))
     (message . ((role . "user")
                 (content . ,(vector `((type . "tool_result") (tool_use_id . "t1")
                                       (content . "answered")))))))))

(defconst agent-monitor-data-test--claude-ask-transcript
  (list (agent-monitor-data-test--claude-line "user" "直して")
        (agent-monitor-data-test--claude-line "assistant" "調べます" :stop "tool_use")
        (agent-monitor-data-test--claude-tool-line "Bash")
        (agent-monitor-data-test--claude-line "user" "tool output" :tool t)
        (agent-monitor-data-test--claude-line "assistant" "候補は A と B です。" :stop "tool_use")
        (agent-monitor-data-test--claude-tool-line "AskUserQuestion")
        (agent-monitor-data-test--claude-answer-line
         '((どちらにしますか？ . "A") (テストも足しますか？ . "足す")))
        (agent-monitor-data-test--claude-line "assistant" "確かめます" :stop "tool_use")
        (agent-monitor-data-test--claude-tool-line "Bash")
        (agent-monitor-data-test--claude-line "user" "tool output" :tool t)
        ;; A question with no text right before it shows its questions.
        (agent-monitor-data-test--claude-tool-line "AskUserQuestion")
        (agent-monitor-data-test--claude-answer-line '((続けますか？ . "続ける")))
        (agent-monitor-data-test--claude-line "assistant" "A にしました" :stop "end_turn"))
  "A fictional transcript of a turn with questions to the user.")

(ert-deftest agent-monitor-data-test-history-questions ()
  ;; The text before a question is a reply; the answers, a prompt.
  (dolist (chunk '(64 1000000))
    (agent-monitor-data-test--with-file file agent-monitor-data-test--claude-ask-transcript
      (let* ((agent-monitor-data-history-chunk chunk)
             (h (agent-monitor-data-make-history
                 file #'agent-monitor-claude--history-event)))
        (should (equal (agent-monitor-data-history-turn h 0)
                       '("続けますか？ → 続ける" . "A にしました")))
        (should (equal (agent-monitor-data-history-turn h 1)
                       '("どちらにしますか？ → A\nテストも足しますか？ → 足す"
                         . "q1\nq2")))
        (should (equal (agent-monitor-data-history-turn h 2)
                       '("直して" . "候補は A と B です。")))
        (should-not (agent-monitor-data-history-turn h 3))))))

(ert-deftest agent-monitor-data-test-history-reads-only-what-it-needs ()
  (agent-monitor-data-test--with-file file
      (append (cl-loop for i below 50
                       append (list (agent-monitor-data-test--claude-line
                                     "user" (format "依頼 %d" i))
                                    (agent-monitor-data-test--claude-line
                                     "assistant" (format "答え %d" i) :stop "end_turn"))))
    (let* ((agent-monitor-data-history-chunk 1024)
           (h (agent-monitor-data-make-history
               file #'agent-monitor-claude--history-event)))
      (should (equal (agent-monitor-data-history-turn h 0) '("依頼 49" . "答え 49")))
      ;; Only the end of the file has been read.
      (should (> (agent-monitor-history-offset h) 0))
      (should (equal (agent-monitor-data-history-turn h 49) '("依頼 0" . "答え 0"))))))

(ert-deftest agent-monitor-data-test-codex-history-event ()
  (let ((prompt (json-serialize '((type . "event_msg")
                                  (payload . ((type . "user_message")
                                              (message . " 直して "))))))
        (reply (json-serialize '((type . "event_msg")
                                 (payload . ((type . "task_complete")
                                             (turn_id . "t1")
                                             (last_agent_message . "直しました"))))))
        (empty (json-serialize '((type . "event_msg")
                                 (payload . ((type . "task_complete")
                                             (last_agent_message . :null))))))
        (other (json-serialize '((type . "response_item")
                                 (payload . ((type . "message")
                                             (text . "user_message")))))))
    (should (equal (agent-monitor-codex--history-event prompt) '(prompt . "直して")))
    ;; Codex versions without user_message events: the user message
    ;; item, without the text Codex adds itself.
    (dolist (case `(("頼みます" . "頼みます")
                    ("# AGENTS.md instructions for /tmp" . nil)
                    ("<environment_context>x</environment_context>" . nil)))
      (should (equal (agent-monitor-codex--history-event
                      (json-serialize
                       `((type . "response_item")
                         (payload . ((type . "message") (role . "user")
                                     (content . ,(vector `((type . "input_text")
                                                           (text . ,(car case))))))))))
                     (and (cdr case) (cons 'prompt (cdr case))))))
    (should (equal (agent-monitor-codex--history-event reply) '(reply . "直しました")))
    ;; An agent message item, written as the turn goes on.
    (should (equal (agent-monitor-codex--history-event
                    (json-serialize
                     `((type . "response_item")
                       (payload . ((type . "message") (role . "assistant")
                                   (content . ,(vector '((type . "output_text")
                                                         (text . "調べます")))))))))
                   '(text . "調べます")))
    (should (equal (agent-monitor-codex--history-event
                    (json-serialize '((type . "event_msg")
                                      (payload . ((type . "turn_aborted")
                                                  (reason . "interrupted"))))))
                   '(end)))
    (should-not (agent-monitor-codex--history-event empty))
    (should-not (agent-monitor-codex--history-event other))))

(ert-deftest agent-monitor-data-test-claude-history-finds-transcript ()
  (let* ((dir (make-temp-file "am-claude" t))
         (agent-monitor-claude-config-dirs (list dir))
         (project (expand-file-name "projects/-tmp-w" dir))
         (session (make-agent-monitor-session :type "claude" :cwd "/tmp/w"
                                              :session-id "s1")))
    (unwind-protect
        (progn
          (make-directory project t)
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file (expand-file-name "s1.jsonl" project)
              (insert (mapconcat #'identity agent-monitor-data-test--claude-transcript "\n")
                      "\n")))
          (should (equal (agent-monitor-data-history-turn
                          (agent-monitor-data-history session) 2)
                         '("最初の依頼" . "最初の答え")))
          ;; agy keeps no history.
          (should-not (agent-monitor-data-history
                       (make-agent-monitor-session :type "agy"))))
      (delete-directory dir t))))

(ert-deftest agent-monitor-data-test-send-vterm ()
  (let ((buf (generate-new-buffer "vt-send"))
        (agent-monitor-data-send-enter-delay 0.2)
        log timers)
    (unwind-protect
        (cl-letf (((symbol-function 'vterm-send-string)
                   (lambda (s &optional paste) (push (list :text s paste) log)))
                  ((symbol-function 'vterm-send-return)
                   (lambda () (push (list :return (current-buffer)) log)))
                  ((symbol-function 'vterm-send-key)
                   (lambda (key &rest _) (push (list :key key (current-buffer)) log)))
                  ((symbol-function 'run-at-time)
                   (lambda (delay _repeat fn &rest args) (push (list delay fn args) timers))))
          ;; A paste has its ESC replaced; Enter waits for the delay.
          (agent-monitor-data-send buf "a\e[201~b\nc" t)
          (should (equal log '((:text "a␛[201~b\nc" t))))
          (should (equal (car (car timers)) 0.2))
          (apply (nth 1 (car timers)) (nth 2 (car timers)))
          (should (equal (car log) (list :return buf)))
          ;; Typed text (a resume command) is left as it is, Enter at once.
          (setq log nil timers nil)
          (agent-monitor-data-send buf "claude --resume x")
          (should (equal (reverse log) `((:text "claude --resume x" nil) (:return ,buf))))
          (should-not timers)
          ;; 0: Enter at once after a paste too.
          (setq log nil)
          (let ((agent-monitor-data-send-enter-delay 0))
            (agent-monitor-data-send buf "x" t))
          (should (equal (reverse log) `((:text "x" t) (:return ,buf))))
          (should-not timers)
          ;; Esc.
          (agent-monitor-data-send-escape buf)
          (should (equal (car log) (list :key "<escape>" buf)))
          ;; The buffer is gone before Enter: nothing is typed.
          (setq log nil)
          (agent-monitor-data-send buf "y" t)
          (kill-buffer buf)
          (apply (nth 1 (car timers)) (nth 2 (car timers)))
          (should-not (assq :return log)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;; --- Guessing Claude's state from its transcript ---

(defun agent-monitor-data-test--entries (&rest lines)
  "Return transcript LINES parsed as `agent-monitor-claude--read-tail' does."
  (mapcar (lambda (line) (json-parse-string line :object-type 'alist)) lines))

(defun agent-monitor-data-test--assistant (stop-reason &optional extra)
  "Return an assistant line that stopped for STOP-REASON, with EXTRA fields."
  (format "{\"type\":\"assistant\"%s,\"message\":{\"stop_reason\":%s,\"content\":[{\"type\":\"text\",\"text\":\"x\"}]}}"
          (or extra "")
          (if stop-reason (format "\"%s\"" stop-reason) "null")))

(defun agent-monitor-data-test--user (text &optional extra)
  "Return a user line saying TEXT, with EXTRA fields."
  (format "{\"type\":\"user\"%s,\"message\":{\"content\":[{\"type\":\"text\",\"text\":%s}]}}"
          (or extra "") (json-encode text)))

(ert-deftest agent-monitor-data-test-claude-turn-state ()
  (let ((prompt (agent-monitor-data-test--user "直して"))
        (tool-use "{\"type\":\"assistant\",\"message\":{\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"name\":\"Bash\"}]}}")
        (tool-result "{\"type\":\"user\",\"toolUseResult\":{},\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"ok\"}]}}")
        (system "{\"type\":\"system\",\"subtype\":\"turn_duration\"}"))
    (cl-flet ((state (&rest lines)
                (agent-monitor-claude--turn-state
                 (apply #'agent-monitor-data-test--entries lines))))
      ;; Nothing to tell from.
      (should-not (state))
      (should-not (state system))
      ;; The turn ended; records that are not messages do not count.
      (dolist (reason '("end_turn" "stop_sequence" "max_tokens" "refusal"))
        (should (equal (state prompt (agent-monitor-data-test--assistant reason) system)
                       "idle")))
      ;; Working: a prompt, a tool call (or a question, which is one),
      ;; a tool result, text before a tool call.
      (should (equal (state prompt) "busy"))
      (should (equal (state prompt tool-use) "busy"))
      (should (equal (state prompt tool-use tool-result) "busy"))
      (should (equal (state prompt (agent-monitor-data-test--assistant nil)) "busy"))
      ;; Interrupted by the user.
      (should (equal (state prompt tool-use
                            (agent-monitor-data-test--user
                             "[Request interrupted by user for tool use]"))
                     "idle"))
      ;; A local command and its output start no turn.
      (dolist (text '("<command-name>/clear</command-name>\n<command-message>clear</command-message>"
                      "<local-command-stdout>Set model to m</local-command-stdout>"
                      "<bash-input>ls</bash-input>"))
        (should (equal (state (agent-monitor-data-test--user text)) "idle")))
      ;; A slash command that sends a prompt (a skill) starts one.
      (should (equal (state (agent-monitor-data-test--user
                             "<command-message>review</command-message>\n<command-name>/review</command-name>"))
                     "busy"))
      ;; The summary after compaction.
      (should (equal (state prompt (agent-monitor-data-test--user
                                    "This session is being continued"
                                    ",\"isCompactSummary\":true"))
                     "idle"))
      ;; Meta and subagent messages are skipped.
      (should (equal (state (agent-monitor-data-test--assistant "end_turn")
                            (agent-monitor-data-test--user
                             "<local-command-caveat>x</local-command-caveat>"
                             ",\"isMeta\":true"))
                     "idle"))
      (should (equal (state tool-result
                            (agent-monitor-data-test--user "skill text" ",\"isMeta\":true"))
                     "busy"))
      (should (equal (state (agent-monitor-data-test--assistant "end_turn")
                            (agent-monitor-data-test--assistant nil ",\"isSidechain\":true"))
                     "idle")))))

(ert-deftest agent-monitor-data-test-claude-estimated-status ()
  (let* ((dir (make-temp-file "claude-config" t))
         (agent-monitor-claude-config-dirs (list dir))
         (agent-monitor-claude--enrich-cache (make-hash-table :test 'equal))
         (cwd "/w/est")
         (vt (generate-new-buffer "*vt-est*"))
         (session (make-agent-monitor-session :type "claude" :pid 4242 :cwd cwd
                                              :status "running" :vterm-buffer vt)))
    (unwind-protect
        (let ((file (agent-monitor-claude--transcript-path cwd "s1")))
          (agent-monitor-data-test--write
           (expand-file-name "sessions/4242.json" dir)
           (format "{\"pid\":4242,\"sessionId\":\"s1\",\"cwd\":\"%s\"}" cwd))
          ;; Before the first prompt: nothing to guess from.
          (agent-monitor-data-reenrich session)
          (should (equal (agent-monitor-session-status session) "running"))
          (should-not (agent-monitor-session-estimated session))
          (should (string-prefix-p "Status reported: no\n"
                                   (agent-monitor-data--get-detail session)))
          ;; A prompt: working, as a guess.
          (agent-monitor-data-test--write file (concat (agent-monitor-data-test--user "直して") "\n"))
          (agent-monitor-data-reenrich session)
          (should (equal (agent-monitor-session-status session) "busy"))
          (should (equal (agent-monitor-session-estimated session) "busy"))
          (should-not (agent-monitor-session-reported session))
          (should-not (agent-monitor-data-reported-p session))
          (should (string-prefix-p "Status reported: no (estimated from transcript)\n"
                                   (agent-monitor-data--get-detail session)))
          ;; The turn ends: the stored guess stays until read again,
          ;; which FRESH does now.
          (with-temp-buffer
            (insert (agent-monitor-data-test--assistant "end_turn") "\n")
            (append-to-file (point-min) (point-max) file))
          (set-file-times file (time-add nil 10))
          (should (equal (agent-monitor-data-current-status session) "busy"))
          (should (equal (agent-monitor-data-current-status session t) "idle"))
          ;; A report wins over the guess.
          (with-current-buffer vt
            (setq agent-monitor-osc--root (list :state "blocked" :app "claude-code" :since 1.0)))
          (agent-monitor-data-reenrich session)
          (should (equal (agent-monitor-session-status session) "waiting"))
          (should (agent-monitor-data-reported-p session))
          (should (equal (agent-monitor-data-current-status session t) "waiting"))
          (should (string-prefix-p "Status reported: yes (OSC 7501)\n"
                                   (agent-monitor-data--get-detail session)))
          ;; Once the report is gone, the guess is back.
          (with-current-buffer vt (setq agent-monitor-osc--root nil))
          (agent-monitor-data-apply-osc session)
          (should (equal (agent-monitor-session-status session) "idle"))
          ;; Other agents are not guessed.
          (should-not (agent-monitor-data-estimate-status
                       (make-agent-monitor-session :type "codex" :cwd cwd))))
      (kill-buffer vt)
      (delete-directory dir t))))

(provide 'agent-monitor-data-test)
;;; agent-monitor-data-test.el ends here
