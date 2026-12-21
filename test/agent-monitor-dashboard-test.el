;;; agent-monitor-dashboard-test.el --- Tests for agent-monitor-dashboard  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-dashboard-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'agent-monitor)

;; Whether a font has the icons depends on the environment, so the cards
;; are checked without them; the tests of the icons bind their own.
(setq agent-monitor-dashboard-type-icons nil)

(defun agent-monitor-dashboard-test--session (since)
  (make-agent-monitor-session
   :type "claude" :pid 1 :status "busy" :title "task" :cwd "/tmp"
   :activity "Writing foo.el" :state-since since
   :children (list (list :id "c1" :state "working" :title "sub" :since since))))

(ert-deftest agent-monitor-dashboard-test-update-elapsed-rewrites-labels-only ()
  (with-temp-buffer
    (agent-monitor-dashboard-mode)
    (should (eq buffer-undo-list t))
    (let ((session (agent-monitor-dashboard-test--session (- (float-time) 5))))
      (agent-monitor-dashboard--render (list session))
      (let ((before (buffer-string)))
        ;; Nothing to change: the buffer is not modified.
        (set-buffer-modified-p nil)
        (agent-monitor-dashboard--update-elapsed)
        (should-not (buffer-modified-p))
        ;; Move the start time back; only the two labels change.
        (let ((inhibit-read-only t)
              (pos (point-min)))
          (while (setq pos (text-property-not-all pos (point-max) 'agent-monitor-since nil))
            (let ((end (next-single-property-change pos 'agent-monitor-since nil (point-max))))
              (put-text-property pos end 'agent-monitor-since (- (float-time) 125))
              (setq pos end))))
        (agent-monitor-dashboard--update-elapsed)
        (should (string-match-p "\\[BUSY 2:0[5-6]\\] claude: task" (buffer-string)))
        (should (string-match-p "└ \\[BUSY 2:0[5-6]\\] sub" (buffer-string)))
        (should (equal (replace-regexp-in-string "\\[BUSY [0-9:]+\\]" "[L]" before)
                       (replace-regexp-in-string "\\[BUSY [0-9:]+\\]" "[L]" (buffer-string))))
        ;; Rewritten labels keep their face and the card's session tag.
        (goto-char (point-min))
        (search-forward "[BUSY 2:")
        (should (eq (get-text-property (point) 'agent-monitor-session) session))
        (should (eq (get-text-property (point) 'face) 'agent-monitor-no-buffer))))))

(ert-deftest agent-monitor-dashboard-test-progress-in-label ()
  (with-temp-buffer
    (agent-monitor-dashboard-mode)
    (agent-monitor-dashboard--render
     (list (make-agent-monitor-session
            :type "claude" :pid 1 :status "busy" :title "task" :cwd "/tmp"
            :progress 40 :state-since (- (float-time) 5))))
    (should (string-match-p "^\\[BUSY 40% 0:0[5-6]\\] claude: task" (buffer-string)))
    ;; The elapsed-time update keeps the percentage.
    (let ((inhibit-read-only t)
          (pos (text-property-not-all (point-min) (point-max) 'agent-monitor-since nil)))
      (put-text-property pos (next-single-property-change pos 'agent-monitor-since)
                         'agent-monitor-since (- (float-time) 125)))
    (agent-monitor-dashboard--update-elapsed)
    (should (string-match-p "^\\[BUSY 40% 2:0[5-6]\\] claude: task" (buffer-string)))
    ;; Without a time the label still shows it.
    (should (equal (agent-monitor-dashboard--status-label "waiting" nil 100)
                   "[ASKING 100%]"))))

(ert-deftest agent-monitor-dashboard-test-labels-without-time-are-static ()
  (with-temp-buffer
    (agent-monitor-dashboard-mode)
    (agent-monitor-dashboard--render
     (list (make-agent-monitor-session :type "claude" :pid 2 :status "idle" :cwd "/tmp")))
    (should-not (text-property-not-all (point-min) (point-max) 'agent-monitor-since nil))
    (should (string-match-p "^\\[IDLE\\] claude" (buffer-string)))))

(defun agent-monitor-dashboard-test--render (sessions &optional compact)
  "Render SESSIONS in a fresh dashboard buffer and return its text."
  (with-current-buffer (get-buffer-create " *agent-monitor-test*")
    (agent-monitor-dashboard-mode)
    (setq-local agent-monitor-dashboard-compact (if (eq compact 'full) nil t))
    (agent-monitor-dashboard--render sessions)
    (buffer-string)))

(ert-deftest agent-monitor-dashboard-test-compact-shapes ()
  (let* ((now (float-time))
         (asking (make-agent-monitor-session
                  :type "claude" :pid 1 :status "waiting" :title "ask" :cwd "/tmp/a"
                  :model "m" :activity "approve Bash: rm x"
                  :last-prompt "please clean" :state-since now))
         (done (make-agent-monitor-session
                :type "claude" :pid 2 :status "done" :title "fin" :cwd "/tmp/d"
                :last-reply "## 結果\n```\ncode\n```\n全部終わりました。\n残りはありません。"
                :last-prompt "do it" :state-since now))
         (busy (make-agent-monitor-session
                :type "codex" :pid 3 :status "busy" :title "work" :cwd "/tmp/b"
                :model "gpt" :context 41700
                :activity "Writing foo.el" :last-prompt "p" :state-since now))
         (idle (make-agent-monitor-session
                :type "claude" :pid 4 :status "idle" :title "rest" :cwd "/tmp/i"
                :last-prompt "p" :state-since now))
         (text (agent-monitor-dashboard-test--render (list asking done busy idle))))
    ;; Every state shows the same fields, one line each.
    (should (string-match-p "\\[ASKING 0:0[0-9]\\] claude: ask\nPath: /tmp/a\nModel: m\nPrompt: please clean\nNow: approve Bash: rm x\n─" text))
    ;; DONE: the reply's first line, Markdown scaffolding dropped.
    (should (string-match-p "\\[DONE 0:0[0-9]\\] claude: fin\nPath: /tmp/d\nPrompt: do it\nReply: 結果 …\n─" text))
    (should (string-match-p "\\[BUSY 0:0[0-9]\\] codex: work\nPath: /tmp/b\nModel: gpt  Context: 41.7K\nPrompt: p\nNow: Writing foo.el\n─" text))
    (should (string-match-p "\\[IDLE 0:0[0-9]\\] claude: rest\nPath: /tmp/i\nPrompt: p\n\\'" text))
    ;; Full view: Path, Model, Prompt, Now, in that order.
    (should (string-match-p
             "\nPath: /tmp/a\nModel: m\nPrompt: please clean\nNow: approve Bash: rm x\n"
             (agent-monitor-dashboard-test--render (list asking) 'full)))
    ;; Full view: the reply takes a few lines.
    (should (string-match-p
             "\nPrompt: do it\nReply: 結果\n       code\n       全部終わりました。 …\n"
             (agent-monitor-dashboard-test--render (list done) 'full)))))

(ert-deftest agent-monitor-dashboard-test-reply-only-when-turn-ended ()
  ;; The reply shows for DONE and IDLE (ghostel turns DONE into IDLE once
  ;; seen); in other states it is from the previous turn.
  (dolist (compact '(nil full))
    (dolist (status '("done" "idle" "busy" "waiting" "error" "running"))
      (let ((text (agent-monitor-dashboard-test--render
                   (list (make-agent-monitor-session
                          :type "claude" :pid 1 :status status :title "t" :cwd "/tmp"
                          :last-prompt "p" :last-reply "the reply"))
                   compact)))
        (should (eq (and (string-match-p "^Reply: the reply$" text) t)
                    (and (member status '("done" "idle")) t)))))))

(ert-deftest agent-monitor-dashboard-test-compact-cuts-each-line ()
  (let* ((long (mapconcat #'identity (make-list 200 "word") " "))
         (session (make-agent-monitor-session
                   :type "claude" :pid 1 :status "done" :title long
                   :cwd (concat "/tmp/" (mapconcat #'identity (make-list 30 "dir") "/")
                                "/project")
                   :model long :last-prompt long :activity long
                   :last-reply (concat long "\nsecond line")))
         (text (agent-monitor-dashboard-test--render (list session)))
         (width (window-width))
         (lines (split-string text "\n" t))
         (card (nthcdr (1+ (length agent-monitor-dashboard-keybinding-hint)) lines)))
    ;; Status line, Path, Model, Prompt, Now, Reply: one line each.
    (should (= (length card) 6))
    (dolist (line card)
      (should (<= (string-width line) (- width 2))))
    ;; The path keeps its end, the project.
    (should (string-match-p "^Path: ….*/dir/project$" text))
    (should (string-match-p "^\\[DONE\\] claude: word.*…$" text))
    (should (string-match-p "^Model: word.*…$" text))
    (dolist (label '("Prompt: word" "Now: word" "Reply: word"))
      (should (string-match-p (concat "^" label ".* …$") text)))
    ;; The full view wraps instead of cutting the path.
    (should (string-match-p "^Path: /tmp/dir/"
                            (agent-monitor-dashboard-test--render (list session) 'full)))))

(ert-deftest agent-monitor-dashboard-test-insert-field-cuts-long-text ()
  ;; Text far longer than the lines shown is cut before wrapping, and the
  ;; lines shown are those of the uncut text.
  (let ((long (mapconcat (lambda (i) (format "w%d" i)) (number-sequence 1 5000) " ")))
    (dolist (max-lines '(1 3))
      (let ((cut (with-temp-buffer
                   (agent-monitor-dashboard--insert-field "Prompt: " long 40 max-lines)
                   (buffer-string)))
            (whole (with-temp-buffer
                     (let ((fill-column 30))
                       (insert long)
                       (fill-region (point-min) (point-max))
                       (split-string (buffer-string) "\n")))))
        (let ((shown (split-string cut "\n" t))
              (expected (cons (concat "Prompt: " (car whole))
                              (mapcar (lambda (l) (concat "        " l))
                                      (seq-take (cdr whole) (1- max-lines))))))
          (should (= (length shown) max-lines))
          (should (equal (butlast shown) (butlast expected)))
          ;; The last line is cut to make room for the ellipsis.
          (let ((last-line (car (last shown))))
            (should (string-suffix-p " …" last-line))
            (should (string-prefix-p (substring last-line 0 -2) (car (last expected))))
            (should (<= (string-width last-line) (- 40 2)))))))))

(ert-deftest agent-monitor-dashboard-test-header-colors-nonzero-counts ()
  (with-temp-buffer
    (agent-monitor-dashboard-mode)
    (agent-monitor-dashboard--update-header
     (list (make-agent-monitor-session :type "claude" :pid 1 :status "busy")
           (make-agent-monitor-session :type "claude" :pid 2 :status "done")))
    (let* ((header header-line-format)
           (face-of (lambda (text)
                      (let ((pos (string-match (regexp-quote text) header)))
                        (should pos)
                        (get-text-property pos 'face header)))))
      (should (eq (funcall face-of "1 busy") 'agent-monitor-status-busy))
      (should (eq (funcall face-of "1 done") 'agent-monitor-status-done))
      (should-not (funcall face-of "0 idle"))
      (should-not (funcall face-of "2 total"))
      (should-not (string-match-p "ASKING" header)))))

(ert-deftest agent-monitor-dashboard-test-quiet-idle-shown-by-default ()
  (should-not (default-value 'agent-monitor-dashboard-stale-after))
  (let ((quiet (make-agent-monitor-session :type "claude" :pid 1 :status "idle"
                                           :title "quiet" :state-since (- (float-time) 4000))))
    (should (string-match-p "\\[IDLE 1:06:[0-9][0-9]\\] claude: quiet"
                            (agent-monitor-dashboard-test--render (list quiet))))))

(ert-deftest agent-monitor-dashboard-test-quiet-idle-collapses ()
  (let* ((old (- (float-time) 4000))
         (quiet (make-agent-monitor-session :type "claude" :pid 1 :status "idle"
                                       :title "quiet" :state-since old))
         (unknown (make-agent-monitor-session :type "claude" :pid 2 :status "idle"
                                         :title "unknown-since"))
         (agent-monitor-dashboard-stale-after 1800))
    (with-current-buffer (get-buffer-create " *agent-monitor-test*")
      (agent-monitor-dashboard-mode)
      (setq agent-monitor-dashboard--sessions (list quiet unknown))
      (agent-monitor-dashboard--render agent-monitor-dashboard--sessions)
      (should-not (string-match-p "quiet\n" (buffer-string)))
      ;; Without a known start, a session is never treated as quiet.
      (should (string-match-p "unknown-since" (buffer-string)))
      (should (string-match-p "… 1 quiet idle hidden (30m\\+)  i:show" (buffer-string)))
      (agent-monitor-dashboard-toggle-quiet-idle)
      (should (string-match-p "\\[IDLE 1:06:[0-9][0-9]\\] claude: quiet" (buffer-string)))
      (should (string-match-p "i:hide" (buffer-string))))))

(ert-deftest agent-monitor-dashboard-test-tint-keeps-foreground ()
  (with-current-buffer (get-buffer-create " *agent-monitor-test*")
    (agent-monitor-dashboard-mode)
    (agent-monitor-dashboard--render
     (list (make-agent-monitor-session :type "claude" :pid 1 :status "waiting" :title "t"
                                       :cwd "/tmp" :vterm-buffer (current-buffer))
           (make-agent-monitor-session :type "claude" :pid 2 :status "done" :title "d"
                                       :cwd "/tmp" :vterm-buffer (current-buffer))))
    (goto-char (point-min))
    (search-forward "[ASKING")
    (let ((face (get-text-property (1- (point)) 'face)))
      (should (memq 'agent-monitor-status-asking (ensure-list face)))
      (should (memq 'agent-monitor-card-asking (ensure-list face)))
      ;; The status face comes first, so its foreground wins.
      (should (eq (car (ensure-list face)) 'agent-monitor-status-asking)))
    ;; DONE cards are not tinted.
    (search-forward "[DONE")
    (should (equal (ensure-list (get-text-property (1- (point)) 'face))
                   '(agent-monitor-status-done)))))

(ert-deftest agent-monitor-dashboard-test-prompt-before-reply ()
  (with-current-buffer (get-buffer-create " *agent-monitor-test*")
    (agent-monitor-dashboard-mode)
    (dolist (compact '(t nil))
      (setq-local agent-monitor-dashboard-compact compact)
      (agent-monitor-dashboard--render
       (list (make-agent-monitor-session :type "claude" :pid 1 :status "done" :title "t"
                                         :cwd "/tmp" :last-prompt "the prompt"
                                         :last-reply "the reply"
                                         :vterm-buffer (current-buffer))))
      (should (string-match-p "^Prompt: the prompt\nReply: the reply$"
                              (buffer-string))))))

(ert-deftest agent-monitor-dashboard-test-claude-last-reply ()
  (require 'agent-monitor-claude)
  (let* ((lines '("{\"type\":\"assistant\",\"message\":{\"model\":\"m1\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"古い応答\"}]}}"
                  "{\"type\":\"user\",\"message\":{\"content\":\"次の依頼\"}}"
                  "{\"type\":\"assistant\",\"message\":{\"model\":\"m2\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"name\":\"Bash\"}]}}"
                  "{\"type\":\"assistant\",\"message\":{\"model\":\"m2\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"新しい応答\"},{\"type\":\"text\",\"text\":\"二段落目\"}]}}"
                  "{\"type\":\"system\",\"subtype\":\"turn_duration\"}"))
         (entries (mapcar (lambda (l) (json-parse-string l :object-type 'alist)) lines))
         (summary (agent-monitor-claude--extract-summary entries)))
    (should (equal (alist-get 'last-reply summary) "新しい応答\n二段落目"))
    (should (equal (alist-get 'model summary) "m2"))
    (should (equal (alist-get 'last-prompt summary) "次の依頼"))))

(ert-deftest agent-monitor-dashboard-test-claude-context ()
  (require 'agent-monitor-claude)
  (let* ((lines '("{\"type\":\"assistant\",\"message\":{\"model\":\"claude-x\",\"usage\":{\"input_tokens\":5,\"cache_creation_input_tokens\":1000,\"cache_read_input_tokens\":40000,\"output_tokens\":300}}}"
                  "{\"type\":\"assistant\",\"isSidechain\":true,\"message\":{\"model\":\"claude-x\",\"usage\":{\"input_tokens\":9,\"cache_read_input_tokens\":9000}}}"
                  "{\"type\":\"assistant\",\"message\":{\"model\":\"<synthetic>\",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}"))
         (entries (mapcar (lambda (l) (json-parse-string l :object-type 'alist)) lines)))
    ;; The newest main message with usage; subagent and all-zero usage skipped.
    (should (equal (alist-get 'context-used
                              (agent-monitor-claude--extract-summary entries))
                   41005))
    (should-not (alist-get 'context-used (agent-monitor-claude--extract-summary nil)))))

(ert-deftest agent-monitor-dashboard-test-tokens-string ()
  (should (equal (agent-monitor-dashboard--tokens-string 41700) "41.7K"))
  (should (equal (agent-monitor-dashboard--tokens-string 200000) "200K"))
  (should (equal (agent-monitor-dashboard--tokens-string 950) "950"))
  (should (equal (agent-monitor-dashboard--tokens-string 1250000) "1.2M")))

(ert-deftest agent-monitor-dashboard-test-context-face ()
  (should (eq (agent-monitor-dashboard--context-face 199999) 'agent-monitor-context-low))
  (should (eq (agent-monitor-dashboard--context-face 200000) 'agent-monitor-context-mid))
  (should (eq (agent-monitor-dashboard--context-face 299999) 'agent-monitor-context-mid))
  (should (eq (agent-monitor-dashboard--context-face 300000) 'agent-monitor-context-high))
  (should (eq (agent-monitor-dashboard--context-face 399999) 'agent-monitor-context-high))
  (should (eq (agent-monitor-dashboard--context-face 400000) 'agent-monitor-context-very-high))
  (should (eq (agent-monitor-dashboard--context-face 599999) 'agent-monitor-context-very-high))
  (should (eq (agent-monitor-dashboard--context-face 600000) 'agent-monitor-context-critical)))

(ert-deftest agent-monitor-dashboard-test-context-colored-when-cut ()
  ;; The token count keeps its face in a line cut to the window width.
  (with-temp-buffer
    (agent-monitor-dashboard--insert-model "claude-opus-5-5" 250000 36)
    (goto-char (point-min))
    (should (search-forward "Context: " nil t))
    (should (looking-at "2.*…$"))
    (should (eq (get-text-property (point) 'face)
                'agent-monitor-context-mid))))

(ert-deftest agent-monitor-dashboard-test-type-icon-before-type ()
  (let* ((agent-monitor-dashboard-type-icons '(("claude" . "C*") ("agy" . "G")))
         (claude (make-agent-monitor-session
                  :type "claude" :pid 1 :status "idle" :title "a" :cwd "/tmp/a"
                  :model "m" :context 41700 :last-prompt "p"))
         ;; agy reports no model: it has no Model: line.
         (agy (make-agent-monitor-session
               :type "agy" :pid 2 :status "idle" :title "b" :cwd "/tmp/b"
               :last-prompt "p"))
         ;; A type without an icon shows the type alone.
         (codex (make-agent-monitor-session
                 :type "codex" :pid 3 :status "idle" :title "c" :cwd "/tmp/c"
                 :model "gpt" :last-prompt "p"))
         (sessions (list claude agy codex)))
    (cl-letf (((symbol-function 'char-displayable-p) (lambda (_char) t)))
      (let ((text (agent-monitor-dashboard-test--render sessions)))
        (should (string-match-p "\\] C\\* claude: a\nPath: /tmp/a\nModel: m  Context: 41.7K\nPrompt: p\n" text))
        (should (string-match-p "\\] G agy: b\nPath: /tmp/b\nPrompt: p\n" text))
        (should (string-match-p "\\] codex: c\nPath: /tmp/c\nModel: gpt\nPrompt: p\n" text)))
      ;; The full view shows them too.
      (should (string-match-p "\\] G agy: b\nPath: /tmp/b\nPrompt: p\n"
                              (agent-monitor-dashboard-test--render (list agy) 'full)))
      ;; The icon has the face of its type; the type keeps its own.
      (with-current-buffer " *agent-monitor-test*"
        (agent-monitor-dashboard-test--render (list claude))
        (goto-char (point-min))
        (search-forward "] C")
        (backward-char)
        (should (eq (get-text-property (point) 'face) 'agent-monitor-icon-claude))
        (should (eq (get-text-property (1+ (point)) 'face) 'agent-monitor-icon-claude))
        (search-forward "C* ")
        (should (eq (get-text-property (point) 'face) 'agent-monitor-label)))
      ;; A cut first line counts the icon.
      (let ((long (make-agent-monitor-session
                   :type "claude" :pid 4 :status "idle" :title (make-string 200 ?x)
                   :cwd "/tmp/d" :last-prompt "p")))
        (with-current-buffer " *agent-monitor-test*"
          (agent-monitor-dashboard-test--render (list long))
          (goto-char (point-min))
          (search-forward "C* claude: ")
          (should (<= (string-width (buffer-substring (line-beginning-position)
                                                      (line-end-position)))
                      (- (window-width) 2)))
          (should (eq (char-before (line-end-position)) ?…)))))
    ;; An icon with a character no font has is left out.
    (cl-letf (((symbol-function 'char-displayable-p) (lambda (char) (/= char ?G))))
      (let ((text (agent-monitor-dashboard-test--render sessions)))
        (should (string-match-p "\\] C\\* claude: a\n" text))
        (should (string-match-p "\\] agy: b\n" text))))
    ;; No icons at all.
    (let ((agent-monitor-dashboard-type-icons nil))
      (cl-letf (((symbol-function 'char-displayable-p) (lambda (_char) t)))
        (let ((text (agent-monitor-dashboard-test--render sessions)))
          (should (string-match-p "\\] claude: a\nPath: /tmp/a\nModel: m  Context: 41.7K\n" text))
          (should (string-match-p "\\] agy: b\nPath: /tmp/b\nPrompt: p\n" text)))))))

(ert-deftest agent-monitor-dashboard-test-type-icons-default ()
  ;; The defaults cover every session type, one character each.
  (let ((icons (eval (car (get 'agent-monitor-dashboard-type-icons 'standard-value)) t)))
    (should (equal (mapcar #'car icons)
                   (mapcar #'cdr agent-monitor-data--agent-programs)))
    (dolist (icon icons)
      (should (= (length (cdr icon)) 1))
      (should (= (string-width (cdr icon)) 1))
      ;; Each has a face with a color of its own.
      (should (facep (intern-soft (concat "agent-monitor-icon-" (car icon))))))
    (should (= (length (delete-dups
                        (mapcar (lambda (icon)
                                  (face-attribute
                                   (intern (concat "agent-monitor-icon-" (car icon)))
                                   :foreground nil t))
                                icons)))
               3))))

(ert-deftest agent-monitor-dashboard-test-claude-reply-behind-large-entry ()
  ;; Claude writes a large attachment entry right after the final reply; the
  ;; title sits after it, inside the first tail window.
  (require 'agent-monitor-claude)
  (let ((file (make-temp-file "transcript" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"type\":\"assistant\",\"message\":{\"model\":\"m\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"最終の応答\"}]}}\n"
                    "{\"type\":\"attachment\",\"blob\":\"" (make-string 70000 ?x) "\"}\n"
                    "{\"type\":\"ai-title\",\"aiTitle\":\"題\"}\n"))
          (let ((summary (agent-monitor-claude--extract-summary
                          (agent-monitor-claude--read-tail-expanding file))))
            (should (equal (alist-get 'title summary) "題"))
            (should (equal (alist-get 'last-reply summary) "最終の応答"))))
      (delete-file file))))

(defmacro agent-monitor-dashboard-test--with-windows (vars &rest body)
  "Split the frame into three windows bound to VARS, run BODY, restore."
  (declare (indent 1))
  `(save-window-excursion
     (delete-other-windows)
     (let* ((,(nth 0 vars) (selected-window))
            (,(nth 1 vars) (split-window ,(nth 0 vars)))
            (,(nth 2 vars) (split-window ,(nth 1 vars))))
       ,@body)))

(defun agent-monitor-dashboard-test--goto-other (buf)
  "Run `agent-monitor-goto-buffer-other-window' with BUF as the session's buffer."
  (let ((session (make-agent-monitor-session :type "claude" :vterm-buffer buf)))
    (cl-letf (((symbol-function 'agent-monitor-dashboard--session-at-point)
               (lambda () session)))
      (agent-monitor-goto-buffer-other-window))))

(defmacro agent-monitor-dashboard-test--with-buffers (&rest body)
  "Run BODY with VT, OTHER and DASH bound to fresh buffers, then kill them.
Names must not start with a space: such buffers are not recorded in
`window-prev-buffers'."
  `(let ((vt (get-buffer-create "*vt-test*"))
         (other (get-buffer-create "*other-test*"))
         (dash (get-buffer-create "*dash-test*")))
     (unwind-protect (progn ,@body)
       (mapc #'kill-buffer (list vt other dash)))))

(defun agent-monitor-dashboard-test--show (window buffer)
  "Show BUFFER in WINDOW and run the hook redisplay would run.
Window change functions do not run in batch mode."
  (set-window-buffer window buffer)
  (with-current-buffer buffer
    (run-hook-with-args 'window-buffer-change-functions window)))

(ert-deftest agent-monitor-dashboard-test-other-window-uses-last-window ()
  ;; W2 showed the buffer first, W3 last.  Emacs' own
  ;; `display-buffer-in-previous-window' would pick W2.
  (agent-monitor-dashboard-test--with-buffers
   (agent-monitor-dashboard-test--with-windows (w1 w2 w3)
     (agent-monitor-data--track-windows vt)
     (set-window-buffer w1 dash)
     (with-selected-window w2
       (switch-to-buffer vt)
       (with-current-buffer vt
         (run-hook-with-args 'window-buffer-change-functions w2))
       (switch-to-buffer other))
     (agent-monitor-dashboard-test--show w3 vt)
     (agent-monitor-dashboard-test--show w3 other)
     (should (eq (agent-monitor-data-last-window vt) w3))
     (select-window w1)
     (agent-monitor-dashboard-test--goto-other vt)
     (should (eq (selected-window) w3))
     (should (eq (window-buffer w3) vt))
     (should (eq (window-buffer w2) other))
     (should (eq (window-buffer w1) dash)))))

(ert-deftest agent-monitor-dashboard-test-record-skips-removed-window ()
  ;; The hook also runs for the window the buffer just left.
  (agent-monitor-dashboard-test--with-buffers
   (agent-monitor-dashboard-test--with-windows (w1 w2 _w3)
     (agent-monitor-data--track-windows vt)
     (agent-monitor-dashboard-test--show w2 vt)
     (agent-monitor-dashboard-test--show w1 vt)
     (set-window-buffer w1 other)
     (with-current-buffer vt
       (run-hook-with-args 'window-buffer-change-functions w1))
     (should (eq (agent-monitor-data-last-window vt) w1))
     ;; Selecting W2, still showing the buffer, makes it the last one.
     (select-window w2)
     (with-current-buffer vt
       (run-hook-with-args 'window-selection-change-functions w2))
     (should (eq (agent-monitor-data-last-window vt) w2))
     ;; Losing selection does not count.
     (agent-monitor-dashboard-test--show w1 vt)
     (with-current-buffer vt
       (run-hook-with-args 'window-selection-change-functions w1))
     (should (eq (agent-monitor-data-last-window vt) w1)))))

(ert-deftest agent-monitor-dashboard-test-record-skips-minibuffer-preview ()
  ;; `consult-buffer' previews the buffer in the selected window while
  ;; the minibuffer is active.  Batch mode has no active minibuffer, so
  ;; `active-minibuffer-window' is stubbed.
  (agent-monitor-dashboard-test--with-buffers
   (agent-monitor-dashboard-test--with-windows (w1 w2 _w3)
     (agent-monitor-data--track-windows vt)
     (agent-monitor-dashboard-test--show w2 vt)
     (set-window-buffer w2 other)
     (should (eq (agent-monitor-data-last-window vt) w2))
     (cl-letf (((symbol-function 'active-minibuffer-window)
                (lambda () (minibuffer-window))))
       (agent-monitor-dashboard-test--show w1 vt)
       (should (eq (agent-monitor-data-last-window vt) w2))
       ;; The preview ends; another buffer was picked.
       (set-window-buffer w1 dash))
     (should (eq (agent-monitor-data-last-window vt) w2))
     ;; Picking the previewed buffer: W1 shows it and is selected on
     ;; leaving the minibuffer.
     (set-window-buffer w1 vt)
     (select-window w1)
     (with-current-buffer vt
       (run-hook-with-args 'window-selection-change-functions w1))
     (should (eq (agent-monitor-data-last-window vt) w1)))))

(ert-deftest agent-monitor-dashboard-test-track-windows-is-buffer-local ()
  (agent-monitor-dashboard-test--with-buffers
   (agent-monitor-dashboard-test--with-windows (_w1 w2 _w3)
     (set-window-buffer w2 vt)
     (agent-monitor-data--track-windows vt)
     (agent-monitor-data--track-windows vt)
     ;; Seeded with the window already showing the buffer.
     (should (eq (agent-monitor-data-last-window vt) w2))
     (with-current-buffer vt
       (should (equal (cl-count #'agent-monitor-data--on-window-buffer
                                window-buffer-change-functions)
                      1)))
     (should-not (memq #'agent-monitor-data--on-window-buffer
                       (default-value 'window-buffer-change-functions)))
     (should-not (memq #'agent-monitor-data--on-window-selection
                       (default-value 'window-selection-change-functions)))
     (with-current-buffer other
       (should-not (memq #'agent-monitor-data--on-window-buffer
                         window-buffer-change-functions))))))

(ert-deftest agent-monitor-dashboard-test-other-window-falls-back ()
  (agent-monitor-dashboard-test--with-buffers
   (agent-monitor-dashboard-test--with-windows (w1 w2 _w3)
     (agent-monitor-data--track-windows vt)
     (set-window-buffer w1 dash)
     ;; The recorded window was deleted.
     (agent-monitor-dashboard-test--show w2 vt)
     (agent-monitor-dashboard-test--show w2 other)
     (delete-window w2)
     (select-window w1)
     (agent-monitor-dashboard-test--goto-other vt)
     (should-not (eq (selected-window) w1))
     (should (eq (window-buffer (selected-window)) vt))
     (should (eq (window-buffer w1) dash)))))

(ert-deftest agent-monitor-dashboard-test-other-window-never-uses-dashboard ()
  (agent-monitor-dashboard-test--with-buffers
   (agent-monitor-dashboard-test--with-windows (w1 _w2 _w3)
     (agent-monitor-data--track-windows vt)
     ;; The buffer was last shown in the dashboard's own window.
     (agent-monitor-dashboard-test--show w1 vt)
     (agent-monitor-dashboard-test--show w1 dash)
     (select-window w1)
     (agent-monitor-dashboard-test--goto-other vt)
     (should-not (eq (selected-window) w1))
     (should (eq (window-buffer (selected-window)) vt))
     (should (eq (window-buffer w1) dash)))))

;;; --- Sending a prompt ---

(defmacro agent-monitor-dashboard-test--with-prompt (vars &rest body)
  "Run BODY with VARS (SESSION SENT) bound, in a dashboard over a vterm VT.
SESSION is a Claude session in VT; SENT collects what is sent to a
vterm as (BUFFER TEXT PASTE), with TEXT :return for Enter, oldest first
once BODY reads it through (funcall SENT).  Enter follows the paste at
once, and the prompt history is kept in HISTORY-FILE, a temporary file."
  (declare (indent 1))
  `(agent-monitor-dashboard-test--with-buffers
    (let* ((,(nth 0 vars) (make-agent-monitor-session
                           :type "claude" :cwd "/tmp" :status "done"
                           :vterm-buffer vt :last-reply "answer"))
           (agent-monitor-dashboard--sessions (list ,(nth 0 vars)))
           (history-file (make-temp-file "am-prompt-history" nil ".eld"))
           (agent-monitor-dashboard-prompt-history-file history-file)
           (agent-monitor-data-send-enter-delay 0)
           (log nil)
           (,(nth 1 vars) (lambda () (reverse log))))
      (ignore history-file)
      (save-window-excursion
        (delete-other-windows)
        (switch-to-buffer dash)
        (cl-letf (((symbol-function 'agent-monitor-dashboard--session-at-point)
                   (lambda () ,(nth 0 vars)))
                  ((symbol-function 'vterm-send-string)
                   (lambda (s &optional paste) (push (list (current-buffer) s paste) log)))
                  ((symbol-function 'vterm-send-return)
                   (lambda () (push (list (current-buffer) :return nil) log))))
          (unwind-protect (progn ,@body)
            (delete-file history-file)
            (dolist (b (buffer-list))
              (when (string-prefix-p "*agent-monitor-prompt" (buffer-name b))
                (kill-buffer b)))))))))

(defun agent-monitor-dashboard-test--report (buf state)
  "Make BUF's Claude report STATE over OSC 7501."
  (with-current-buffer buf
    (setq agent-monitor-osc--root
          (and state (list :state state :app "claude-code" :since 1.0)))))

(ert-deftest agent-monitor-dashboard-test-prompt-abbreviated-cwd ()
  ;; The tab line abbreviates the directory once, and again only after it
  ;; changes.
  (with-temp-buffer
    (let ((session (make-agent-monitor-session :type "claude" :cwd "/tmp/a"))
          (calls 0))
      (cl-letf (((symbol-function 'abbreviate-file-name)
                 (lambda (name) (setq calls (1+ calls)) (concat "~" name))))
        (should (equal (agent-monitor-dashboard--prompt-abbreviated-cwd session) "~/tmp/a"))
        (should (equal (agent-monitor-dashboard--prompt-abbreviated-cwd session) "~/tmp/a"))
        (should (= calls 1))
        (setf (agent-monitor-session-cwd session) "/tmp/b")
        (should (equal (agent-monitor-dashboard--prompt-abbreviated-cwd session) "~/tmp/b"))
        (should (= calls 2))
        (setf (agent-monitor-session-cwd session) nil)
        (should (equal (agent-monitor-dashboard--prompt-abbreviated-cwd session) "~?"))
        (should (= calls 3))))))

(ert-deftest agent-monitor-dashboard-test-prompt-send ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--report vt "idle")
    ;; `s' opens the session's prompt buffer below the dashboard.
    (agent-monitor-send-prompt)
    (should (eq major-mode 'agent-monitor-prompt-mode))
    (should (equal (buffer-name) "*agent-monitor-prompt: *vt-test**"))
    (should (= (length (window-list)) 2))
    ;; Where it sends to on the first line (the tab line), its keys on
    ;; the second (the header line).
    (should (equal (agent-monitor-dashboard--prompt-target) " To claude /tmp [IDLE]"))
    ;; (`format-mode-line' gives "" in batch mode, so the forms are
    ;; evaluated.)
    (should (equal (eval (cadr tab-line-format) t) " To claude /tmp [IDLE]"))
    (let ((keys (eval (cadr header-line-format) t)))
      (should (equal keys " C-c C-c:Send  C-c C-k:Cancel  M-p/M-n/M-r:History  C-c ?:Help"))
      ;; Keys in bold, as `agent-monitor-help-key'.
      (should (eq (get-text-property 1 'face keys) 'agent-monitor-help-key))
      (should (eq (get-text-property 8 'face keys) 'agent-monitor-label)))
    ;; Several lines are pasted as they are, then Enter.
    (insert "first line\nsecond line\n\n")
    (agent-monitor-prompt-send)
    (should (equal (funcall sent)
                   (list (list vt "first line\nsecond line" t)
                         (list vt :return nil))))
    ;; The prompt buffer is gone; the dashboard is back.
    (should-not (get-buffer "*agent-monitor-prompt: *vt-test**"))
    (should (= (length (window-list)) 1))
    (should (eq (window-buffer) dash))))

(ert-deftest agent-monitor-dashboard-test-prompt-refused-keeps-text ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    ;; Busy, asking, erroring, or not yet reporting: nothing is sent,
    ;; and the text stays.
    (agent-monitor-send-prompt)
    (insert "wait for me")
    (dolist (state '("working" "blocked" "error" nil))
      (agent-monitor-dashboard-test--report vt state)
      (agent-monitor-prompt-send)
      (should-not (funcall sent))
      (should (equal (buffer-string) "wait for me")))
    ;; A report from another agent in the buffer does not count.
    (with-current-buffer vt
      (setq agent-monitor-osc--root (list :state "idle" :app "codex" :since 1.0)))
    (agent-monitor-prompt-send)
    (should-not (funcall sent))
    ;; Closing and reopening keeps the draft; once DONE it is sent.
    (quit-window)
    (agent-monitor-send-prompt)
    (should (equal (buffer-string) "wait for me"))
    (agent-monitor-dashboard-test--report vt "done")
    (agent-monitor-prompt-send)
    (should (equal (car (funcall sent)) (list vt "wait for me" t)))))

(ert-deftest agent-monitor-dashboard-test-prompt-empty-and-cancel ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--report vt "idle")
    (agent-monitor-send-prompt)
    (insert " \n ")
    (agent-monitor-prompt-send)
    (should-not (funcall sent))
    (should (eq major-mode 'agent-monitor-prompt-mode))
    ;; `C-c C-k' drops the text and closes the buffer.
    (agent-monitor-prompt-cancel)
    (should-not (get-buffer "*agent-monitor-prompt: *vt-test**"))
    (should (eq (window-buffer) dash))
    (should-not (funcall sent))))

(ert-deftest agent-monitor-dashboard-test-prompt-needs-live-vterm ()
  (let ((buf (generate-new-buffer "vt-send")))
    (kill-buffer buf)
    (should (equal (agent-monitor-dashboard--prompt-refusal
                    (make-agent-monitor-session :type "claude" :vterm-buffer buf))
                   "No terminal buffer linked to this session"))))

(ert-deftest agent-monitor-dashboard-test-prompt-history ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--report vt "idle")
    (dolist (text '("first" "second\nline" "first"))
      (agent-monitor-send-prompt)
      (insert text)
      (agent-monitor-prompt-send))
    ;; Newest first, one copy of each.
    (should (equal (agent-monitor-dashboard--prompt-history-read) '("first" "second\nline")))
    ;; A prompt refused is not saved.
    (agent-monitor-dashboard-test--report vt "working")
    (agent-monitor-send-prompt)
    (insert "draft")
    (agent-monitor-prompt-send)
    (should (equal (agent-monitor-dashboard--prompt-history-read) '("first" "second\nline")))
    ;; M-p goes back, M-n forward, and past the newest the draft returns.
    (should (eq (key-binding (kbd "M-p")) #'agent-monitor-prompt-history-previous))
    (should (eq (key-binding (kbd "M-n")) #'agent-monitor-prompt-history-next))
    (should (string-match-p "M-p/M-n/M-r:History" (agent-monitor-dashboard--prompt-header)))
    (agent-monitor-prompt-history-previous)
    (should (equal (buffer-string) "first"))
    (agent-monitor-prompt-history-previous)
    (should (equal (buffer-string) "second\nline"))
    (should (= (point) (point-max)))
    (agent-monitor-prompt-history-previous)
    (should (equal (buffer-string) "second\nline"))
    (agent-monitor-prompt-history-next)
    (should (equal (buffer-string) "first"))
    (agent-monitor-prompt-history-next)
    (should (equal (buffer-string) "draft"))
    (agent-monitor-prompt-history-next)
    (should (equal (buffer-string) "draft"))
    ;; A prompt brought back is edited and sent like any other.
    (agent-monitor-prompt-history-previous)
    (agent-monitor-prompt-history-previous)
    (insert " again")
    (agent-monitor-dashboard-test--report vt "done")
    (agent-monitor-prompt-send)
    (should (equal (car (last (funcall sent) 2)) (list vt "second\nline again" t)))
    (should (equal (agent-monitor-dashboard--prompt-history-read)
                   '("second\nline again" "first" "second\nline")))))

(ert-deftest agent-monitor-dashboard-test-prompt-history-search ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--report vt "idle")
    (dolist (text '("third" "second\nline" "first"))
      (agent-monitor-send-prompt)
      (insert text)
      (agent-monitor-prompt-send))
    (agent-monitor-send-prompt)
    (insert "draft")
    (should (eq (key-binding (kbd "M-r")) #'agent-monitor-prompt-history-search))
    (let (table hist)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection _pred require-match _initial history)
                   (setq table collection hist history)
                   (should require-match)
                   "second\nline")))
        (agent-monitor-prompt-history-search))
      ;; Newest first, and the UI is told not to sort them.
      (should (equal (all-completions "" table) '("first" "second\nline" "third")))
      (should (eq (completion-metadata-get (completion-metadata "" table nil)
                                           'display-sort-function)
                  #'identity))
      ;; The prompts stay out of the minibuffer history.
      (should (eq hist t)))
    (should (equal (buffer-string) "second\nline"))
    ;; M-p and M-n go on from the prompt picked; the draft comes back.
    (agent-monitor-prompt-history-previous)
    (should (equal (buffer-string) "third"))
    (agent-monitor-prompt-history-next)
    (agent-monitor-prompt-history-next)
    (should (equal (buffer-string) "first"))
    (agent-monitor-prompt-history-next)
    (should (equal (buffer-string) "draft"))
    ;; Picking nothing leaves the prompt as it is.
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "")))
      (agent-monitor-prompt-history-search))
    (should (equal (buffer-string) "draft"))
    (should-not agent-monitor-dashboard--prompt-history-index)))

(ert-deftest agent-monitor-dashboard-test-prompt-history-text-properties ()
  ;; Text copied from a Markdown buffer has properties that hold a
  ;; buffer, which cannot be read back; they must not cost the history.
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--report vt "idle")
    (dolist (text (list "old"
                        (propertize "# Title" 'markdown-heading (list 1 8 vt))
                        "new"))
      (agent-monitor-send-prompt)
      (insert text)
      (agent-monitor-prompt-send))
    (let ((saved (agent-monitor-dashboard--prompt-history-read)))
      (should (equal saved '("new" "# Title" "old")))
      (should-not (text-properties-at 0 (nth 1 saved))))))

(ert-deftest agent-monitor-dashboard-test-prompt-history-set-aside ()
  ;; A file that does not read as a history is kept under another name
  ;; before a new history is written.
  (dolist (content '("(\"a\" #<buffer x>)" "(\"cut off" "\"not a list\""))
    (let* ((dir (make-temp-file "am-prompt-history" t))
           (file (expand-file-name "history.eld" dir))
           (agent-monitor-dashboard-prompt-history-file file)
           (inhibit-message t))
      (unwind-protect
          (progn
            (with-temp-file file (insert ";; comment\n" content))
            ;; Reading alone leaves the file where it is.
            (should-not (agent-monitor-dashboard--prompt-history-read))
            (should (equal (directory-files dir nil "\\`history") '("history.eld")))
            (agent-monitor-dashboard--prompt-history-add "new")
            (should (equal (agent-monitor-dashboard--prompt-history-read) '("new")))
            (let ((bad (directory-files dir t "\\.bad-[0-9]+\\'")))
              (should (= (length bad) 1))
              (should (equal (with-temp-buffer
                               (insert-file-contents (car bad))
                               (buffer-string))
                             (concat ";; comment\n" content)))))
        (delete-directory dir t))))
  ;; An empty file, or one with only comments, is an empty history.
  (dolist (content '("" ";; comment\n\n"))
    (let* ((dir (make-temp-file "am-prompt-history" t))
           (file (expand-file-name "history.eld" dir))
           (agent-monitor-dashboard-prompt-history-file file))
      (unwind-protect
          (progn
            (with-temp-file file (insert content))
            (agent-monitor-dashboard--prompt-history-add "new")
            (should (equal (agent-monitor-dashboard--prompt-history-read) '("new")))
            (should (equal (directory-files dir nil "\\`history") '("history.eld"))))
        (delete-directory dir t)))))

(ert-deftest agent-monitor-dashboard-test-prompt-history-file ()
  (let* ((dir (make-temp-file "am-prompt-history" t))
         (file (expand-file-name "sub/history.eld" dir))
         (agent-monitor-dashboard-prompt-history-file file)
         (agent-monitor-dashboard-prompt-history-length 3))
    (unwind-protect
        (progn
          (should-not (agent-monitor-dashboard--prompt-history-read))
          ;; The directory is made; only the owner reads the file.
          (agent-monitor-dashboard--prompt-history-add "一行目\n二行目")
          (should (equal (agent-monitor-dashboard--prompt-history-read) '("一行目\n二行目")))
          (should (= (logand (file-modes file) #o077) 0))
          ;; What another Emacs saved meanwhile is kept.
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file file (prin1 '("other" "一行目\n二行目") (current-buffer))))
          (agent-monitor-dashboard--prompt-history-add "a")
          (agent-monitor-dashboard--prompt-history-add "b")
          ;; Cut to the length.
          (should (equal (agent-monitor-dashboard--prompt-history-read) '("b" "a" "other")))
          ;; A file that is not a history reads as empty.
          (with-temp-file file (insert "(unbalanced"))
          (let ((inhibit-message t))
            (should-not (agent-monitor-dashboard--prompt-history-read)))
          ;; nil keeps none.
          (let ((agent-monitor-dashboard-prompt-history-file nil))
            (agent-monitor-dashboard--prompt-history-add "c")
            (should-not (agent-monitor-dashboard--prompt-history-read))
            (with-temp-buffer
              (agent-monitor-prompt-mode)
              (insert "mine")
              (let ((inhibit-message t))
                (agent-monitor-prompt-history-previous))
              (should (equal (buffer-string) "mine")))))
      (delete-directory dir t))))

(defun agent-monitor-dashboard-test--report-change (buf state)
  "Make BUF's Claude report STATE and run the change functions, as a report does."
  (agent-monitor-dashboard-test--report buf state)
  (run-hook-with-args 'agent-monitor-osc-change-functions buf))

(defmacro agent-monitor-dashboard-test--with-messages (&rest body)
  "Run BODY with MESSAGES collecting the messages shown, newest first."
  `(let ((messages nil)
         (agent-monitor-osc-mode t)
         (agent-monitor-notify-function nil))
     (cl-letf (((symbol-function 'message)
                (lambda (fmt &rest args)
                  (when fmt (push (apply #'format fmt args) messages)))))
       ,@body)))

(ert-deftest agent-monitor-dashboard-test-prompt-submit-checked ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--with-messages
     (agent-monitor-dashboard-test--report-change vt "done")
     (agent-monitor-send-prompt)
     (insert "go")
     (agent-monitor-prompt-send)
     (should (= (length (buffer-local-value 'agent-monitor-notify--watchers vt)) 1))
     ;; ghostel may acknowledge DONE as IDLE on the paste: not enough.
     (agent-monitor-dashboard-test--report-change vt "idle")
     (should (= (length (buffer-local-value 'agent-monitor-notify--watchers vt)) 1))
     ;; Working: taken, nothing said.
     (agent-monitor-dashboard-test--report-change vt "working")
     (should-not (buffer-local-value 'agent-monitor-notify--watchers vt))
     (should-not (cl-some (lambda (m) (string-match-p "did not start" m)) messages))
     ;; No change in time: said so.
     (agent-monitor-dashboard-test--report-change vt "done")
     (agent-monitor-send-prompt)
     (insert "again")
     (agent-monitor-prompt-send)
     (with-current-buffer vt
       (agent-monitor-notify--watch-timeout vt (car agent-monitor-notify--watchers)))
     (should (string-match-p "\\*vt-test\\* did not start working within 5s" (car messages)))
     ;; Without the mode no change is seen, so nothing is watched.
     (let ((agent-monitor-osc-mode nil))
       (agent-monitor-send-prompt)
       (insert "third")
       (agent-monitor-prompt-send)
       (should-not (buffer-local-value 'agent-monitor-notify--watchers vt))))))

(ert-deftest agent-monitor-dashboard-test-interrupt ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--with-messages
     (let (keys)
       (cl-letf (((symbol-function 'vterm-send-key)
                  (lambda (key &rest _) (push (list (current-buffer) key) keys))))
         ;; Only a BUSY or ASKING agent is sent Esc.
         (dolist (state '("idle" "done" "error" nil))
           (agent-monitor-dashboard-test--report-change vt state)
           (agent-monitor-interrupt)
           (should-not keys))
         (should (equal (car messages)
                        "Not interrupted: the agent is RUNNING (only BUSY or ASKING)"))
         ;; BUSY: Esc, then the agent stopping is reported.
         (agent-monitor-dashboard-test--report-change vt "working")
         (agent-monitor-interrupt)
         (should (equal keys (list (list vt "<escape>"))))
         (agent-monitor-dashboard-test--report-change vt "idle")
         (should (equal (car messages) "*vt-test* stopped: IDLE"))
         ;; ASKING that does not end: said so.
         (agent-monitor-dashboard-test--report-change vt "blocked")
         (agent-monitor-interrupt)
         (should (= (length keys) 2))
         (with-current-buffer vt
           (agent-monitor-notify--watch-timeout vt (car agent-monitor-notify--watchers)))
         (should (equal (car messages) "*vt-test* did not stop within 3s"))))
     ;; C-c C-k in the dashboard, the reply buffer, and the detail
     ;; buffer; C-c C-c is left to the prompt buffer, which sends.
     (dolist (map (list agent-monitor-dashboard-mode-map
                        agent-monitor-reply-keys-mode-map
                        agent-monitor-detail-mode-map))
       (should (eq (lookup-key map (kbd "C-c C-k")) #'agent-monitor-interrupt))
       (should-not (functionp (lookup-key map (kbd "C-c C-c"))))))))

(ert-deftest agent-monitor-dashboard-test-unread-first-and-marked ()
  (let ((bufs (list (generate-new-buffer "u-read") (generate-new-buffer "u-error")
                    (generate-new-buffer "u-asking"))))
    (unwind-protect
        (let ((done-read (make-agent-monitor-session
                          :type "claude" :pid 1 :status "done" :cwd "/tmp"
                          :vterm-buffer (nth 0 bufs) :title "read"))
              (error-unread (make-agent-monitor-session
                             :type "claude" :pid 2 :status "error" :cwd "/tmp"
                             :vterm-buffer (nth 1 bufs)
                             :title (concat "failed " (make-string 200 ?x))))
              (asking (make-agent-monitor-session
                       :type "claude" :pid 3 :status "waiting" :cwd "/tmp"
                       :vterm-buffer (nth 2 bufs) :title "asks")))
          (dolist (b (cdr bufs))
            (with-current-buffer b (setq agent-monitor-notify--unread t)))
          ;; ASKING first, then the unread, then by state.
          (should (equal (agent-monitor-dashboard--sort-sessions
                          (list done-read error-unread asking))
                         (list asking error-unread done-read)))
          (with-temp-buffer
            (agent-monitor-dashboard-mode)
            (let ((agent-monitor-dashboard-compact t))
              (agent-monitor-dashboard--render (list error-unread done-read)))
            (goto-char (point-min))
            (should (re-search-forward "^● \\[ERROR\\] claude: failed x" nil t))
            (should (eq (get-text-property (match-beginning 0) 'face) 'agent-monitor-unread))
            ;; The mark counts in the width the title is cut to.
            (should (<= (string-width (buffer-substring (line-beginning-position)
                                                        (line-end-position)))
                        (- (window-width) 2)))
            (should (re-search-forward "^\\[DONE\\] claude: read$" nil t))))
      (mapc #'kill-buffer bufs))))

;;; --- Reply buffer ---

(defun agent-monitor-dashboard-test--reply-text (session)
  "Return the text the reply buffer shows for SESSION."
  (with-temp-buffer
    (agent-monitor-dashboard--insert-reply session)
    (buffer-string)))

(ert-deftest agent-monitor-dashboard-test-reply-text ()
  (let ((reply "## 結論\n\n```elisp\n(foo)\n```\n\n- 項目"))
    ;; DONE: the header, the prompt, and the reply as written.
    (let ((text (agent-monitor-dashboard-test--reply-text
                 (make-agent-monitor-session
                  :type "claude" :cwd "/tmp/w" :status "done"
                  :last-prompt "聞いた" :last-reply reply))))
      (should (string-prefix-p
               (concat "s:Send  M-p/M-n:Older/Newer  o:Other Win  d:Dired  G:Magit\n"
                       "g:Refresh  C-c C-k:Stop  q:Back  ?:Help\n")
               text))
      (should (string-match-p "^\\[DONE\\] claude /tmp/w\nPrompt: 聞いた\n─+\n\n## 結論" text))
      ;; The rule before the reply keeps its face under font lock.
      (let ((rule (1+ (string-match "\n─+\n\n## 結論" text))))
        (should (eq (get-text-property rule 'face text) 'agent-monitor-separator))
        (should (eq (get-text-property rule 'font-lock-face text) 'agent-monitor-separator)))
      (should (string-suffix-p (concat reply "\n") text))
      (should-not (string-match-p "previous turn" text)))
    ;; Without a history, in other states, the card's reply is the
    ;; previous turn's.
    (should (string-match-p
             "previous turn"
             (agent-monitor-dashboard-test--reply-text
              (make-agent-monitor-session :type "claude" :status "busy"
                                          :last-reply reply))))
    ;; IDLE counts as finished: ghostel turns DONE into IDLE.
    (should-not (string-match-p
                 "previous turn"
                 (agent-monitor-dashboard-test--reply-text
                  (make-agent-monitor-session :type "claude" :status "idle"
                                              :last-reply reply))))
    ;; agy's reply is the first line it reports, and the buffer says so.
    (let ((text (agent-monitor-dashboard-test--reply-text
                 (make-agent-monitor-session :type "agy" :status "idle"
                                             :last-prompt "数えて" :last-reply "1"))))
      (should (string-match-p
               "^Prompt: 数えて\n(Only the first line: agy reports no more of its reply.)\n─+\n\n1\n"
               text))
      (should-not (string-match-p "previous turn" text)))
    (should-not (string-match-p
                 "Only the first line"
                 (agent-monitor-dashboard-test--reply-text
                  (make-agent-monitor-session :type "claude" :status "done"
                                              :last-reply reply))))
    ;; A turn from the history is shown as it is, whatever the state.
    (dolist (status '("busy" "blocked" "done"))
      (with-temp-buffer
        (agent-monitor-dashboard--insert-reply
         (make-agent-monitor-session :type "claude" :status status
                                     :last-reply reply)
         '("依頼" . "候補は A と B です。") 0)
        (should (string-match-p "^Prompt: 依頼$" (buffer-string)))
        (should (string-match-p "^候補は A と B です。$" (buffer-string)))
        (should-not (string-match-p "previous turn" (buffer-string)))))
    ;; The header shows when the reply was written, or else the prompt.
    (let* ((stamp (lambda (text time) (agent-monitor-data-stamp-time text time)))
           (shown (lambda (time)
                    (format-time-string "%Y-%m-%d %H:%M" (parse-iso8601-time-string time))))
           (prompt (funcall stamp "依頼" "2026-12-09T02:44:27.233Z"))
           (session (make-agent-monitor-session :type "claude" :cwd "/tmp/w"
                                                :status "done")))
      (with-temp-buffer
        (agent-monitor-dashboard--insert-reply
         session (cons prompt (funcall stamp "答え" "2026-12-09T03:10:00.000Z")) 1)
        (should (string-match-p
                 (concat "^\\[DONE\\] claude /tmp/w  "
                         (funcall shown "2026-12-09T03:10:00.000Z")
                         "  (1 turn back)$")
                 (buffer-string))))
      (with-temp-buffer
        (agent-monitor-dashboard--insert-reply session (list prompt) 0)
        (should (string-match-p
                 (concat "^\\[DONE\\] claude /tmp/w  "
                         (funcall shown "2026-12-09T02:44:27.233Z") "$")
                 (buffer-string)))))
    ;; The turn under way, before the agent writes anything.
    (with-temp-buffer
      (agent-monitor-dashboard--insert-reply
       (make-agent-monitor-session :type "claude" :status "busy"
                                   :last-reply reply)
       '("依頼") 0)
      (should (string-match-p "^Prompt: 依頼$" (buffer-string)))
      (should (string-match-p "Nothing written in this turn yet" (buffer-string)))
      (should-not (string-match-p "Now:" (buffer-string))))
    ;; While the agent asks or works, what it reports comes before the
    ;; newest reply, written or not.
    (dolist (turn '(("依頼") ("依頼" . "候補です")))
      (with-temp-buffer
        (agent-monitor-dashboard--insert-reply
         (make-agent-monitor-session :type "claude" :status "waiting"
                                     :activity "answer: どちらにしますか？ (A · B)")
         turn 0)
        (should (string-match-p
                 "^Prompt: 依頼\nNow: answer: どちらにしますか？ (A · B)\n─+\n\n"
                 (buffer-string)))))
    ;; Not for an older page, nor once the agent is done.
    (with-temp-buffer
      (agent-monitor-dashboard--insert-reply
       (make-agent-monitor-session :type "claude" :status "busy" :activity "Writing foo.el")
       '("依頼" . "候補です") 1)
      (should-not (string-match-p "Now:" (buffer-string))))
    (with-temp-buffer
      (agent-monitor-dashboard--insert-reply
       (make-agent-monitor-session :type "claude" :status "done" :activity "x")
       '("依頼" . "候補です") 0)
      (should-not (string-match-p "Now:" (buffer-string))))
    ;; No reply (agy).
    (should (string-match-p
             "No reply recorded"
             (agent-monitor-dashboard-test--reply-text
              (make-agent-monitor-session :type "agy" :status "done"))))))

(ert-deftest agent-monitor-dashboard-test-reply-follows-latest-session ()
  ;; A collection replaced the session object; `g' shows the new data.
  (let* ((vt (generate-new-buffer "vt-reply"))
         (old (make-agent-monitor-session :type "claude" :status "done"
                                          :vterm-buffer vt :last-reply "old"))
         (new (make-agent-monitor-session :type "claude" :status "done"
                                          :vterm-buffer vt :last-reply "new"))
         (agent-monitor-dashboard--sessions (list new)))
    (unwind-protect
        (with-temp-buffer
          (agent-monitor-reply-mode)
          (setq agent-monitor-dashboard--reply-session old)
          (agent-monitor-reply-refresh)
          (should (eq agent-monitor-dashboard--reply-session new))
          (should (string-match-p "^new$" (buffer-string))))
      (kill-buffer vt))))

(ert-deftest agent-monitor-dashboard-test-reply-clears-done-unread ()
  ;; `r' clears the unread mark of a DONE agent only.
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (dolist (case '(("blocked" . t) ("error" . t) ("done" . nil)))
      (agent-monitor-dashboard-test--report vt (car case))
      (with-current-buffer vt (setq agent-monitor-notify--unread t))
      (with-current-buffer dash
        (agent-monitor-show-reply))
      (should (eq (and (agent-monitor-notify-unread-p vt) t) (cdr case)))
      (agent-monitor-reply-quit))))

(ert-deftest agent-monitor-dashboard-test-reply-open-send-quit ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    ;; `r' shows the reply in the same window; `q' kills it and goes back.
    (agent-monitor-show-reply)
    (should (equal (buffer-name (window-buffer)) "*agent-monitor-reply*"))
    (should (string-match-p "^answer$" (buffer-string)))
    (agent-monitor-reply-quit)
    (should (eq (window-buffer) dash))
    (should-not (get-buffer "*agent-monitor-reply*"))
    ;; `s' in the reply buffer opens the prompt buffer; once sent, the
    ;; reply buffer is killed, going back to the dashboard.
    (agent-monitor-show-reply)
    (agent-monitor-dashboard-test--report vt "done")
    (agent-monitor-reply-send-prompt)
    (should (eq major-mode 'agent-monitor-prompt-mode))
    (insert "next")
    (agent-monitor-prompt-send)
    (should (equal (funcall sent) (list (list vt "next" t) (list vt :return nil))))
    (should (equal (mapcar #'window-buffer (window-list)) (list dash)))
    (should-not (get-buffer "*agent-monitor-reply*"))))

(ert-deftest agent-monitor-dashboard-test-reply-history ()
  (let* ((file (make-temp-file "am-history" nil ".jsonl"))
         (line (lambda (type text &optional stop)
                 (json-serialize
                  `((type . ,type)
                    (message . ((role . ,type)
                                ,@(and stop `((stop_reason . ,stop)))
                                (content . ,(vector `((type . "text")
                                                       (text . ,text))))))))))
         (session (make-agent-monitor-session :type "claude" :cwd "/tmp"
                                              :status "done" :last-reply "c"))
         (agent-monitor-dashboard--sessions (list session)))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file file
              (dolist (turn '(("依頼A" . "答えA") ("依頼B" . "答えB") ("依頼C" . "答えC")))
                (insert (funcall line "user" (car turn)) "\n"
                        (funcall line "assistant" (cdr turn) "end_turn") "\n"))))
          (save-window-excursion
            (cl-letf (((symbol-function 'agent-monitor-dashboard--session-at-point)
                       (lambda () session))
                      ((symbol-function 'agent-monitor-data-history)
                       (lambda (_) (agent-monitor-data-make-history
                                    file #'agent-monitor-claude--history-event))))
              (agent-monitor-show-reply)
              (with-current-buffer "*agent-monitor-reply*"
                (unwind-protect
                    (let ((shows (lambda (prompt reply)
                                   (and (string-match-p (concat "^Prompt: " prompt "$")
                                                        (buffer-string))
                                        (string-match-p (concat "^" reply "$")
                                                        (buffer-string))))))
                      (should (string-match-p "M-p/M-n:Older/Newer" (buffer-string)))
                      ;; The newest turn first.
                      (should (funcall shows "依頼C" "答えC"))
                      (should-not (string-match-p "turns? back" (buffer-string)))
                      ;; `M-p' goes back, with each reply's prompt.
                      (agent-monitor-reply-older)
                      (should (funcall shows "依頼B" "答えB"))
                      (should (string-match-p "(1 turn back)" (buffer-string)))
                      (agent-monitor-reply-older)
                      (should (funcall shows "依頼A" "答えA"))
                      (should (string-match-p "(2 turns back)" (buffer-string)))
                      ;; Nothing older: it stays.
                      (agent-monitor-reply-older)
                      (should (= agent-monitor-dashboard--reply-index 2))
                      ;; `M-n' comes forward; `g' goes back to the newest.
                      (agent-monitor-reply-newer)
                      (should (funcall shows "依頼B" "答えB"))
                      (agent-monitor-reply-refresh)
                      (should (funcall shows "依頼C" "答えC"))
                      (agent-monitor-reply-newer)
                      (should (= agent-monitor-dashboard--reply-index 0)))
                  (kill-buffer))))))
      (delete-file file))))

(ert-deftest agent-monitor-dashboard-test-reply-o-and-d ()
  ;; `o' and `d' act on the session whose reply is shown, as in the
  ;; dashboard.
  (let* ((dir (make-temp-file "am-reply-dired" t))
         (vt (generate-new-buffer "vt-reply-o"))
         (session (make-agent-monitor-session :type "agy" :cwd dir :status "done"
                                              :vterm-buffer vt))
         (agent-monitor-dashboard--sessions (list session)))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'agent-monitor-dashboard--session-at-point)
                     (lambda () session)))
            (agent-monitor-show-reply))
          (with-current-buffer "*agent-monitor-reply*"
            (unwind-protect
                (progn
                  (should (eq (key-binding (kbd "o"))
                              #'agent-monitor-goto-buffer-other-window))
                  (should (eq (key-binding (kbd "d")) #'agent-monitor-open-dired))
                  (should (eq (agent-monitor-dashboard--session-at-point) session))
                  (agent-monitor-goto-buffer-other-window)
                  (should (get-buffer-window vt))
                  (with-current-buffer "*agent-monitor-reply*"
                    (agent-monitor-open-dired))
                  (should (get-buffer-window (car (dired-buffers-for-dir dir)))))
              (kill-buffer "*agent-monitor-reply*"))))
      (mapc #'kill-buffer (dired-buffers-for-dir dir))
      (kill-buffer vt)
      (delete-directory dir t))))

;; `G' runs `magit-status' as if typed in the session's directory, in
;; the dashboard and in the reply buffer.  magit is replaced by a stub.
(ert-deftest agent-monitor-dashboard-test-open-magit ()
  (let* ((dir (make-temp-file "am-magit" t))
         (sub (expand-file-name "sub" dir))
         (session (make-agent-monitor-session :type "agy" :cwd sub :status "done"))
         (agent-monitor-dashboard--sessions (list session))
         (calls nil))
    (make-directory sub)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-monitor-dashboard--session-at-point)
                   (lambda () session))
                  ((symbol-function 'require)
                   (let ((orig (symbol-function 'require)))
                     (lambda (feature &rest args)
                       (if (eq feature 'magit) 'magit (apply orig feature args)))))
                  ((symbol-function 'magit-status)
                   (lambda (&optional directory _cache)
                     (interactive)
                     (push (list directory default-directory
                                 (called-interactively-p 'any))
                           calls))))
          (with-temp-buffer
            (agent-monitor-dashboard-mode)
            (should (eq (key-binding (kbd "G")) #'agent-monitor-open-magit))
            (agent-monitor-open-magit))
          (should (equal (car calls)
                         (list nil (file-name-as-directory sub) t)))
          (save-window-excursion
            (agent-monitor-show-reply)
            (with-current-buffer "*agent-monitor-reply*"
              (unwind-protect
                  (progn
                    (should (eq (key-binding (kbd "G")) #'agent-monitor-open-magit))
                    (agent-monitor-open-magit))
                (kill-buffer "*agent-monitor-reply*"))))
          (should (= (length calls) 2))
          (should (equal (car calls)
                         (list nil (file-name-as-directory sub) t)))
          ;; A missing directory does not call magit.
          (setf (agent-monitor-session-cwd session) (expand-file-name "gone" dir))
          (agent-monitor-open-magit)
          (should (= (length calls) 2)))
      (delete-directory dir t))))

(ert-deftest agent-monitor-dashboard-test-reply-without-history ()
  ;; agy keeps no history: the card's last reply shows, and `P' says so.
  (let* ((session (make-agent-monitor-session :type "agy" :cwd "/tmp"
                                              :status "done" :last-prompt "p"))
         (agent-monitor-dashboard--sessions (list session)))
    (save-window-excursion
      (cl-letf (((symbol-function 'agent-monitor-dashboard--session-at-point)
                 (lambda () session)))
        (agent-monitor-show-reply))
      (with-current-buffer "*agent-monitor-reply*"
        (unwind-protect
            (progn
              (should (string-match-p "No reply recorded" (buffer-string)))
              (let ((said nil))
                (cl-letf (((symbol-function 'message)
                           (lambda (fmt &rest args) (setq said (apply #'format fmt args)))))
                  (agent-monitor-reply-older))
                (should (equal said "No reply history for this agent")))
              (should (= agent-monitor-dashboard--reply-index 0)))
          (kill-buffer))))))

;; Runs only when markdown-mode is on `load-path', e.g. with
;; -L <dir of markdown-mode.el>; skipped otherwise.
(ert-deftest agent-monitor-dashboard-test-reply-markdown ()
  (skip-unless (require 'markdown-mode nil t))
  (let* ((session (make-agent-monitor-session
                   :type "claude" :cwd "/tmp" :status "done"
                   :last-reply "## Title\n\n**bold** text\n"))
         (agent-monitor-dashboard--sessions (list session))
         (markdown-ran nil)
         ;; As in a config where read-only buffers enter `view-mode'.
         (view-read-only t)
         (reply-ran nil)
         (markdown-mode-hook (list (lambda () (setq markdown-ran t))))
         (agent-monitor-reply-hook (list (lambda () (setq reply-ran t)))))
    (save-window-excursion
      (cl-letf (((symbol-function 'agent-monitor-dashboard--session-at-point)
                 (lambda () session)))
        (agent-monitor-show-reply))
      (with-current-buffer "*agent-monitor-reply*"
        (unwind-protect
            (progn
              (should (eq major-mode 'gfm-view-mode))
              (should buffer-read-only)
              (should-not view-mode)
              (should-not markdown-ran)
              (should reply-ran)
              (should agent-monitor-reply-keys-mode)
              ;; The reply buffer's keys win over `gfm-view-mode''s.
              (should (eq (key-binding (kbd "q")) #'agent-monitor-reply-quit))
              (should (eq (key-binding (kbd "s")) #'agent-monitor-reply-send-prompt))
              (should (eq (key-binding (kbd "g")) #'agent-monitor-reply-refresh))
              ;; Markup is hidden once fontified.
              (font-lock-ensure)
              (goto-char (point-min))
              (search-forward "**")
              (should (invisible-p (1- (point))))
              ;; The header keeps its face through font lock, as
              ;; `font-lock-face' (font lock cannot be on in batch mode).
              (goto-char (point-min))
              (search-forward "[DONE")
              (should (eq (get-text-property (1- (point)) 'font-lock-face)
                          'agent-monitor-status-done)))
          (kill-buffer))))))

;;; --- Fitting tables to the window ---

(defconst agent-monitor-dashboard-test--wide-table
  (concat "| 項目 | 結果 | 確度 |\n"
          "|:---|---|:---:|\n"
          "| グローバルな hook など | 足しません。hook は**バッファローカル**で、"
          "このバッファにだけ効きます。 | 確認済み |\n"
          "| パス | `/Users/example/a/very/long/path/without/spaces.el` を読む "
          "[リンク](https://example.com) | 推測 |")
  "A table too wide for 40 columns.")

(defun agent-monitor-dashboard-test--bars (line)
  "Return the number of unescaped bars in LINE."
  (let ((n 0))
    (dotimes (i (length line) n)
      (when (and (eq (aref line i) ?|)
                 (not (and (> i 0) (eq (aref line (1- i)) ?\\))))
        (setq n (1+ n))))))

(ert-deftest agent-monitor-dashboard-test-fit-table-to-width ()
  (dolist (width '(30 40 60))
    (let ((lines (split-string (agent-monitor-dashboard--fit-tables
                                agent-monitor-dashboard-test--wide-table width)
                               "\n")))
      (dolist (line lines)
        ;; Every line fits and keeps the three columns.
        (should (<= (string-width line) width))
        (should (= (agent-monitor-dashboard-test--bars line) 4)))
      ;; The header keeps its alignment colons; later rules are plain.
      (should (string-match-p "\\`|:-+|-+|:-+:|\\'" (nth 1 lines)))
      (should (= (cl-count-if (lambda (l) (string-match-p "\\`|-+|-+|-+|\\'" l)) lines) 1))
      ;; Markup is gone, and each column holds all of its text.
      (let ((column (lambda (k)
                      (mapconcat (lambda (line)
                                   (replace-regexp-in-string
                                    " " "" (nth k (split-string line "|"))))
                                 (cl-remove-if (lambda (l) (string-match-p "\\`|[-:]" l))
                                               lines)
                                 ""))))
        (should-not (string-match-p "\\*\\*\\|`\\|https" (mapconcat #'identity lines "")))
        (should (string-match-p "足しません。hookはバッファローカルで" (funcall column 2)))
        (should (string-match-p "/Users/example/a/very/long/path/without/spaces.elを読むリンク"
                                (funcall column 2)))
        (should (equal (funcall column 3) "確度確認済み推測"))))))

(ert-deftest agent-monitor-dashboard-test-fit-table-leaves-others ()
  (let ((code (concat "```\n" agent-monitor-dashboard-test--wide-table "\n```")))
    ;; A table in code stays.
    (should (equal (agent-monitor-dashboard--fit-tables code 40) code))
    ;; Text around a fitted table is kept.
    (let ((out (agent-monitor-dashboard--fit-tables
                (concat "前\n" agent-monitor-dashboard-test--wide-table "\n後") 40)))
      (should (string-prefix-p "前\n| " out))
      (should (string-suffix-p " |\n後" out)))))

(ert-deftest agent-monitor-dashboard-test-fit-table-pads-narrow ()
  ;; A table that fits keeps its markup and colons, its cells padded by
  ;; character width so the bars line up.
  (should (equal (agent-monitor-dashboard--fit-tables
                  (concat "前\n\n| モデル | 1 回目 |\n|---|--:|\n"
                          "| qwen | 5/13 |\n| ornith | **10/13** |\n\n後")
                  40)
                 (concat "前\n\n"
                         "| モデル | 1 回目    |\n"
                         "|--------|----------:|\n"
                         "| qwen   | 5/13      |\n"
                         "| ornith | **10/13** |\n\n後")))
  ;; A row with too few cells is filled; one with too many is cut.
  (should (equal (agent-monitor-dashboard--fit-tables
                  "| a | b |\n|---|---|\n| x |\n| y | z | w |" 40)
                 "| a | b |\n|---|---|\n| x |   |\n| y | z |"))
  ;; Markup counts toward the width: this table needs 10 columns, not 6.
  (let ((table "| **ab** |\n|---|\n| c |"))
    (should (equal (agent-monitor-dashboard--fit-tables table 10)
                   "| **ab** |\n|--------|\n| c      |"))
    (should-not (string-match-p "\\*" (agent-monitor-dashboard--fit-tables table 9)))))

(ert-deftest agent-monitor-dashboard-test-table-column-widths ()
  ;; Short columns keep their width; the rest share what is left.
  (let ((widths (agent-monitor-dashboard--table-column-widths '(4 60 8) 40)))
    (should (equal (nth 0 widths) 4))
    (should (equal (nth 2 widths) 8))
    (should (= (apply #'+ widths) 40)))
  (let ((widths (agent-monitor-dashboard--table-column-widths '(22 70 8) 30)))
    (should (= (apply #'+ widths) 30))
    (should (< (nth 0 widths) (nth 1 widths))))
  ;; Too narrow: every column still gets the minimum.
  (should (equal (agent-monitor-dashboard--table-column-widths '(20 20) 3)
                 (list agent-monitor-dashboard--table-min-width
                       agent-monitor-dashboard--table-min-width))))

(ert-deftest agent-monitor-dashboard-test-reply-fit-width ()
  ;; Tables are fitted to the window's width less the margin.
  (save-window-excursion
    (delete-other-windows)
    (should (= (agent-monitor-dashboard--reply-fit-width (selected-window))
               (- (window-body-width) agent-monitor-dashboard--reply-table-margin)))
    (should (= agent-monitor-dashboard--reply-table-margin 5))))

(ert-deftest agent-monitor-dashboard-test-reply-refits-on-width-change ()
  (let* ((session (make-agent-monitor-session
                   :type "claude" :cwd "/tmp" :status "done"
                   :last-reply (concat "intro\n" agent-monitor-dashboard-test--wide-table)))
         (agent-monitor-dashboard--sessions (list session)))
    (save-window-excursion
      (cl-letf (((symbol-function 'agent-monitor-dashboard--session-at-point)
                 (lambda () session)))
        (agent-monitor-show-reply))
      (with-current-buffer "*agent-monitor-reply*"
        (unwind-protect
            (progn
              (should (memq #'agent-monitor-dashboard--reply-refit
                            window-configuration-change-hook))
              (should (eql agent-monitor-dashboard--reply-width
                           (agent-monitor-dashboard--reply-fit-width (selected-window))))
              ;; Same width: nothing is redrawn.
              (let ((tick (buffer-modified-tick)))
                (agent-monitor-dashboard--reply-refit)
                (should (= tick (buffer-modified-tick))))
              ;; Another width: redrawn, staying on the same line.
              (setq agent-monitor-dashboard--reply-width 10)
              (forward-line 5)
              (let ((tick (buffer-modified-tick)))
                (agent-monitor-dashboard--reply-refit)
                (should (/= tick (buffer-modified-tick)))
                (should (= (line-number-at-pos) 6))
                (should (eql agent-monitor-dashboard--reply-width
                             (agent-monitor-dashboard--reply-fit-width (selected-window))))))
          (kill-buffer))))))

(ert-deftest agent-monitor-dashboard-test-hint-follows-keymap ()
  ;; The hint shows the keys the keymap has: a key bound elsewhere moves
  ;; with it, and a command bound to no key is left out.
  (let ((map (make-sparse-keymap))
        (row '((agent-monitor-reply-send-prompt . "Send")
               ((agent-monitor-reply-older agent-monitor-reply-newer) . "Older/Newer")
               (agent-monitor-open-dired . "Dired"))))
    (define-key map (kbd "C-c s") #'agent-monitor-reply-send-prompt)
    (define-key map (kbd "[") #'agent-monitor-reply-older)
    (define-key map (kbd "]") #'agent-monitor-reply-newer)
    (should (equal (agent-monitor-dashboard--hint-row-string row map)
                   "C-c s:Send  [/]:Older/Newer"))
    ;; A pair is shown only with both keys.
    (define-key map (kbd "]") nil)
    (should (equal (agent-monitor-dashboard--hint-row-string row map) "C-c s:Send"))
    (should-not (agent-monitor-dashboard--hint-row-string
                 '((agent-monitor-open-dired . "Dired")) map))))

(ert-deftest agent-monitor-dashboard-test-help-key-in-each-buffer ()
  (dolist (map (list agent-monitor-dashboard-mode-map
                     agent-monitor-reply-keys-mode-map
                     agent-monitor-detail-mode-map))
    (should (eq (lookup-key map (kbd "?")) #'agent-monitor-show-keys)))
  ;; In the prompt buffer `?' is typed, so help is on C-c ?.
  (should (eq (lookup-key agent-monitor-prompt-mode-map (kbd "C-c ?"))
              #'agent-monitor-show-keys))
  (should-not (lookup-key agent-monitor-prompt-mode-map (kbd "?"))))

(ert-deftest agent-monitor-dashboard-test-launch-key-in-reply-buffer ()
  ;; x starts a new session in the reply buffer as in the dashboard.
  (dolist (map (list agent-monitor-dashboard-mode-map
                     agent-monitor-reply-keys-mode-map))
    (should (eq (lookup-key map (kbd "x")) #'agent-monitor-launch))))

(ert-deftest agent-monitor-dashboard-test-show-keys ()
  ;; The list comes from the buffer's keymap, in its order, with a key
  ;; bound there by the user too; M- keys are named as such.
  (let ((agent-monitor-prompt-mode-map (copy-keymap agent-monitor-prompt-mode-map)))
    (define-key agent-monitor-prompt-mode-map (kbd "C-c C-z") #'ignore)
    (with-temp-buffer
      (agent-monitor-prompt-mode)
      (save-window-excursion (agent-monitor-show-keys))
      (with-current-buffer "*agent-monitor-keys*"
        (unwind-protect
            (let ((text (buffer-string)))
              (should (string-match-p "^C-c C-c  Send the prompt" text))
              (should (string-match-p "^M-p      " text))
              (should (string-match-p "^C-c C-z  " text))
              (should (< (string-match "^C-c C-c" text) (string-match "^C-c C-k" text)
                         (string-match "^M-p" text))))
          (kill-buffer)))))
  (with-temp-buffer
    (fundamental-mode)
    (agent-monitor-dashboard-test--with-messages
     (agent-monitor-show-keys)
     (should (equal (car messages) "Not an agent-monitor buffer")))))

(ert-deftest agent-monitor-dashboard-test-reply-reading-keys ()
  (with-temp-buffer
    (agent-monitor-reply-mode)
    (agent-monitor-reply-keys-mode 1)
    (dolist (binding '(("n" . next-line) ("p" . previous-line)
                       ("f" . forward-char) ("b" . backward-char)
                       ("l" . recenter-top-bottom) ("v" . scroll-up-command)
                       ("V" . scroll-down-command)
                       ("N" . agent-monitor-reply-next-heading)
                       ("P" . agent-monitor-reply-previous-heading)
                       ("M-p" . agent-monitor-reply-older)
                       ("M-n" . agent-monitor-reply-newer)))
      (should (eq (key-binding (kbd (car binding))) (cdr binding))))
    ;; Without markdown-mode there are no headings, and no error.
    (agent-monitor-dashboard-test--with-messages
     (agent-monitor-reply-next-heading 1)
     (agent-monitor-reply-previous-heading 1)
     (should (equal messages '("No headings: markdown-mode is not available"
                               "No headings: markdown-mode is not available"))))))

(ert-deftest agent-monitor-dashboard-test-detail-buffer ()
  (let* ((session (make-agent-monitor-session :type "claude" :cwd "/tmp" :status "idle"))
         (agent-monitor-dashboard--sessions (list session))
         (special-q (lookup-key special-mode-map (kbd "q")))
         (detail "Status reported: no\n"))
    (cl-letf (((symbol-function 'agent-monitor-data--get-detail)
               (lambda (_) detail)))
      (save-window-excursion
        (with-temp-buffer
          (insert (propertize "card\n" 'agent-monitor-session session))
          (goto-char (point-min))
          (switch-to-buffer (current-buffer))
          (agent-monitor-show-detail)
          (unwind-protect
              (progn
                (should (eq major-mode 'agent-monitor-detail-mode))
                ;; The keys of the session act on the session shown.
                (should (eq (agent-monitor-dashboard--session-at-point) session))
                (should (string-prefix-p
                         (concat "s:Send  o:Other Win  d:Dired  G:Magit\n"
                                 "g:Refresh  C-c C-k:Stop  q:Back  ?:Help\n")
                         (buffer-string)))
                (should (string-suffix-p detail (buffer-string)))
                ;; `g' reads the detail again.
                (setq detail "Status reported: yes (OSC 7501)\n")
                (agent-monitor-detail-refresh)
                (should (string-suffix-p detail (buffer-string)))
                (should (eq (key-binding (kbd "q")) #'agent-monitor-detail-quit))
                ;; Other special-mode buffers keep their `q'.
                (should (eq (lookup-key special-mode-map (kbd "q")) special-q)))
            (kill-buffer "*agent-monitor-detail*")))))))

;;; --- Status guessed from the transcript ---

(ert-deftest agent-monitor-dashboard-test-estimated-label ()
  (let ((session (make-agent-monitor-session
                  :type "claude" :pid 1 :status "idle" :estimated "idle"
                  :title "task" :cwd "/tmp" :vterm-buffer (current-buffer))))
    ;; A guess has a question mark, on the card and in the reply buffer.
    (should (string-match-p "^\\[IDLE\\?\\] claude: task$"
                            (agent-monitor-dashboard-test--render (list session))))
    (should (string-match-p "^\\[IDLE\\?\\] claude /tmp$"
                            (agent-monitor-dashboard-test--reply-text session)))
    ;; Not once a report sets the status.
    (setf (agent-monitor-session-reported session) t)
    (should (string-match-p "^\\[IDLE\\] claude: task$"
                            (agent-monitor-dashboard-test--render (list session))))))

(defmacro agent-monitor-dashboard-test--with-guess (&rest body)
  "Run BODY with GUESS as what Claude's transcript says when read.
RECHECKS counts the re-reads scheduled."
  `(let ((guess nil)
         (rechecks 0))
     (cl-letf (((symbol-function 'agent-monitor-claude-estimate-status)
                (lambda (_session) guess))
               ((symbol-function 'agent-monitor-dashboard--schedule-recheck)
                (lambda (_session) (cl-incf rechecks))))
       ,@body)))

(ert-deftest agent-monitor-dashboard-test-prompt-estimated ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--with-messages
     (agent-monitor-dashboard-test--with-guess
      (agent-monitor-dashboard-test--report vt nil)
      (agent-monitor-send-prompt)
      (insert "go")
      ;; No report, no transcript: not sent.
      (agent-monitor-prompt-send)
      (should-not (funcall sent))
      (should (equal (car messages)
                     "Not sent: the agent is RUNNING (only IDLE or DONE takes a prompt)"))
      ;; Working, as the transcript says when read at sending.
      (setq guess "busy")
      (agent-monitor-prompt-send)
      (should-not (funcall sent))
      (should (equal (car messages)
                     "Not sent: the agent is BUSY? (only IDLE or DONE takes a prompt)"))
      ;; The tab line shows the guess on record.
      (setf (agent-monitor-session-estimated session) "idle")
      (should (equal (agent-monitor-dashboard--prompt-target) " To claude /tmp [IDLE?]"))
      ;; Its turn ended: sent.  No report will come to watch for, so the
      ;; transcript is read again soon instead.
      (setq guess "idle")
      (agent-monitor-prompt-send)
      (should (equal (funcall sent) (list (list vt "go" t) (list vt :return nil))))
      (should-not (buffer-local-value 'agent-monitor-notify--watchers vt))
      (should (= rechecks 1))))))

(ert-deftest agent-monitor-dashboard-test-interrupt-estimated ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--with-messages
     (agent-monitor-dashboard-test--with-guess
      (let (keys)
        (cl-letf (((symbol-function 'vterm-send-key)
                   (lambda (key &rest _) (push (list (current-buffer) key) keys))))
          (agent-monitor-dashboard-test--report vt nil)
          (setq guess "idle")
          (agent-monitor-interrupt)
          (should-not keys)
          (should (equal (car messages)
                         "Not interrupted: the agent is IDLE? (only BUSY or ASKING)"))
          ;; Working by the transcript: Esc, then read again; no report
          ;; to watch for.
          (setq guess "busy")
          (agent-monitor-interrupt)
          (should (equal keys (list (list vt "<escape>"))))
          (should (= rechecks 1))
          (should-not (buffer-local-value 'agent-monitor-notify--watchers vt))))))))

;;; --- Slash commands in the prompt buffer ---

(ert-deftest agent-monitor-dashboard-test-prompt-slash-command-not-watched ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--with-messages
     (agent-monitor-dashboard-test--report-change vt "idle")
     (agent-monitor-send-prompt)
     (insert "/clear")
     (agent-monitor-prompt-send)
     (should (equal (car (funcall sent)) (list vt "/clear" t)))
     ;; /clear starts no work, so none is waited for.
     (should-not (buffer-local-value 'agent-monitor-notify--watchers vt)))))

(ert-deftest agent-monitor-dashboard-test-prompt-command-completion ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (agent-monitor-dashboard-test--report vt "idle")
    (let ((agent-monitor-dashboard-prompt-commands '("clear" "btw")))
      ;; A hook that rebuilds the list (as one merging it with cape)
      ;; still leaves the commands first.
      (let ((text-mode-hook (list (lambda ()
                                    (setq-local completion-at-point-functions
                                                (list #'ignore))))))
        (agent-monitor-send-prompt))
      (should (equal completion-at-point-functions
                     (list #'agent-monitor-dashboard--prompt-command-capf #'ignore)))
      ;; A / alone offers them all, for Corfu too.
      (insert "/")
      (let ((result (agent-monitor-dashboard--prompt-command-capf)))
        (should (equal (cl-subseq result 0 3) (list 1 2 '("/clear" "/btw"))))
        (should (eq (plist-get (nthcdr 3 result) :company-prefix-length) t))
        (should (eq (plist-get (nthcdr 3 result) :exclusive) 'no)))
      (insert "cl")
      (completion-at-point)
      (should (equal (buffer-string) "/clear"))
      ;; Blanks before it are fine, and point may be inside it.
      (erase-buffer)
      (insert "\n  /btw")
      (backward-char 2)
      (should (equal (cl-subseq (agent-monitor-dashboard--prompt-command-capf) 0 2)
                     (list 4 8)))
      ;; Not after other text, nor without a slash.
      (dolist (text '("see /cl" "cl" "a\n/cl"))
        (erase-buffer)
        (insert text)
        (should-not (agent-monitor-dashboard--prompt-command-capf)))
      ;; Claude's commands only.
      (erase-buffer)
      (insert "/")
      (setf (agent-monitor-session-type session) "codex")
      (should-not (agent-monitor-dashboard--prompt-command-capf)))))

;;; --- Reply buffer's directory ---

(ert-deftest agent-monitor-dashboard-test-reply-default-directory ()
  (agent-monitor-dashboard-test--with-prompt (session sent)
    (let ((dir (make-temp-file "am-cwd" t)))
      (unwind-protect
          (progn
            ;; Relative paths in the reply open from the session's cwd.
            (setf (agent-monitor-session-cwd session) dir)
            (agent-monitor-show-reply)
            (should (equal default-directory (file-name-as-directory dir)))
            (agent-monitor-reply-quit)
            ;; A cwd that is gone is not used.
            (delete-directory dir)
            (let ((before default-directory))
              (agent-monitor-show-reply)
              (should (equal default-directory before))
              (agent-monitor-reply-quit)))
        (when (file-directory-p dir) (delete-directory dir))))))

(provide 'agent-monitor-dashboard-test)
;;; agent-monitor-dashboard-test.el ends here
