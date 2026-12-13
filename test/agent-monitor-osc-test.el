;;; agent-monitor-osc-test.el --- Tests for agent-monitor-osc  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-osc-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'agent-monitor-osc)
(require 'agent-monitor-data)

(defun agent-monitor-osc-test--b64 (text)
  (base64-encode-string (encode-coding-string text 'utf-8) t))

(defun agent-monitor-osc-test--seq (body &optional bel)
  (concat "\e]7501;" body (if bel "\a" "\e\\")))

;;; --- Parsing ---

(ert-deftest agent-monitor-osc-test-parse-query ()
  (should (equal (agent-monitor-osc-parse-body "?") '(query)))
  (should (equal (agent-monitor-osc-parse-body " ? ") '(query))))

(ert-deftest agent-monitor-osc-test-parse-root-report ()
  (let ((r (cdr (agent-monitor-osc-parse-body
                 (concat "state=blocked:app=claude-code:kind=question:msg="
                         (agent-monitor-osc-test--b64 "answer: 好きな色? (赤 · 青)"))))))
    (should (equal (plist-get r :state) "blocked"))
    (should (null (plist-get r :id)))
    (should (equal (plist-get r :kind) "question"))
    (should (equal (plist-get r :app) "claude-code"))
    (should (equal (plist-get r :msg) "answer: 好きな色? (赤 · 青)"))))

(ert-deftest agent-monitor-osc-test-parse-child-report ()
  (let ((r (cdr (agent-monitor-osc-parse-body
                 (concat "state=working:app=claude-code:id=abf5901aadf5ca193:title="
                         (agent-monitor-osc-test--b64 "作業ディレクトリの ls"))))))
    (should (equal (plist-get r :id) "abf5901aadf5ca193"))
    (should (equal (plist-get r :title) "作業ディレクトリの ls"))))

(ert-deftest agent-monitor-osc-test-parse-unpadded-base64 ()
  (let ((enc (replace-regexp-in-string "=+\\'" "" (agent-monitor-osc-test--b64 "ab"))))
    (should (equal (plist-get (cdr (agent-monitor-osc-parse-body (concat "state=working:msg=" enc)))
                          :msg)
                   "ab"))))

(ert-deftest agent-monitor-osc-test-parse-rejects ()
  ;; No state, unknown state, malformed id, control characters in msg.
  (should-not (agent-monitor-osc-parse-body "app=codex"))
  (should-not (agent-monitor-osc-parse-body "state=sleeping"))
  (should-not (agent-monitor-osc-parse-body "state=working:id=bad id"))
  (should-not (agent-monitor-osc-parse-body "state=working:id=a//b"))
  (should-not (agent-monitor-osc-parse-body
               (concat "state=working:msg=" (agent-monitor-osc-test--b64 "a\nb"))))
  (should-not (agent-monitor-osc-parse-body "state=working:msg=a"))
  (should-not (agent-monitor-osc-parse-body (concat "state=idle:x=" (make-string 4100 ?a)))))

(ert-deftest agent-monitor-osc-test-parse-skips-malformed-pairs ()
  (let ((r (cdr (agent-monitor-osc-parse-body "state=idle:Bad=1:app=co dex:noequals"))))
    (should (equal (plist-get r :state) "idle"))
    (should (null (plist-get r :app)))))

(ert-deftest agent-monitor-osc-test-parse-kind-and-progress-scope ()
  (let ((working (cdr (agent-monitor-osc-parse-body "state=working:kind=question:progress=042")))
        (idle (cdr (agent-monitor-osc-parse-body "state=idle:progress=10")))
        (over (cdr (agent-monitor-osc-parse-body "state=working:progress=101"))))
    (should (null (plist-get working :kind)))
    (should (equal (plist-get working :progress) 42))
    (should (null (plist-get idle :progress)))
    (should (null (plist-get over :progress)))))

(ert-deftest agent-monitor-osc-test-display-text ()
  (should (equal (agent-monitor-osc-display-text "  a‮b  ") "ab"))
  (should (null (agent-monitor-osc-display-text "​")))
  (let ((agent-monitor-osc-text-max-length 5))
    (should (equal (agent-monitor-osc-display-text "abcdefg") "abcd…"))))

;;; --- Stream scanning ---

(defun agent-monitor-osc-test--feed (chunks)
  "Feed CHUNKS through the advice into a fresh buffer.
Return (BUFFER REPLIES CHANGES)."
  (let ((buf (generate-new-buffer " *osc-test*"))
        (replies 0)
        (changes 0)
        (agent-monitor-osc-mode t))
    (let ((agent-monitor-osc-change-functions (list (lambda (_b) (cl-incf changes)))))
      (cl-letf (((symbol-function 'process-buffer) (lambda (_p) buf))
                ((symbol-function 'process-send-string)
                 (lambda (_p s)
                   (should (equal s agent-monitor-osc--query-reply))
                   (cl-incf replies))))
        (dolist (c chunks)
          (agent-monitor-osc--scan 'fake-process c))))
    (list buf replies changes)))

(defconst agent-monitor-osc-test--stream
  (concat "\e[?25l" (agent-monitor-osc-test--seq "?") "\e[c"
          "hello \e[31mred\e[0m"
          (agent-monitor-osc-test--seq "state=idle:app=claude-code")
          "more text"
          (agent-monitor-osc-test--seq
           (concat "state=working:app=claude-code:msg="
                   (agent-monitor-osc-test--b64 "Writing foo.el"))
           t)
          (agent-monitor-osc-test--seq
           (concat "state=working:app=claude-code:id=c1:title="
                   (agent-monitor-osc-test--b64 "sub task")))
          "\e[1;1H tail")
  "Output holding a probe, two root reports, and a child report.")

(defun agent-monitor-osc-test--check-final (buf)
  (let ((root (agent-monitor-osc-state buf))
        (children (agent-monitor-osc-children buf)))
    (should (equal (plist-get root :state) "working"))
    (should (equal (plist-get root :msg) "Writing foo.el"))
    (should (equal (plist-get root :app) "claude-code"))
    (should (= (length children) 1))
    (should (equal (plist-get (car children) :id) "c1"))
    (should (equal (plist-get (car children) :title) "sub task"))
    (should (null (buffer-local-value 'agent-monitor-osc--pending buf)))))

(ert-deftest agent-monitor-osc-test-scan-whole ()
  (pcase-let ((`(,buf ,replies ,changes)
               (agent-monitor-osc-test--feed (list agent-monitor-osc-test--stream))))
    (unwind-protect
        (progn
          (should (= replies 1))
          (should (= changes 1))
          (agent-monitor-osc-test--check-final buf))
      (kill-buffer buf))))

(ert-deftest agent-monitor-osc-test-scan-every-split ()
  ;; Splitting the stream anywhere must give the same result.
  (let ((s agent-monitor-osc-test--stream))
    (dotimes (i (1+ (length s)))
      (pcase-let ((`(,buf ,replies ,_)
                   (agent-monitor-osc-test--feed (list (substring s 0 i) (substring s i)))))
        (unwind-protect
            (progn
              (should (= replies 1))
              (agent-monitor-osc-test--check-final buf))
          (kill-buffer buf))))))

(ert-deftest agent-monitor-osc-test-scan-byte-by-byte ()
  (pcase-let ((`(,buf ,replies ,_)
               (agent-monitor-osc-test--feed
                (mapcar #'char-to-string agent-monitor-osc-test--stream))))
    (unwind-protect
        (progn
          (should (= replies 1))
          (agent-monitor-osc-test--check-final buf))
      (kill-buffer buf))))

(ert-deftest agent-monitor-osc-test-scan-no-reply-when-mode-off ()
  (let ((buf (generate-new-buffer " *osc-test*"))
        (agent-monitor-osc-mode nil))
    (unwind-protect
        (cl-letf (((symbol-function 'process-buffer) (lambda (_p) buf))
                  ((symbol-function 'process-send-string)
                   (lambda (&rest _) (error "Must not reply"))))
          (agent-monitor-osc--scan 'fake-process (agent-monitor-osc-test--seq "?")))
      (kill-buffer buf))))

(ert-deftest agent-monitor-osc-test-overlong-open-body-is-dropped ()
  (pcase-let ((`(,buf ,_ ,_)
               (agent-monitor-osc-test--feed
                (list (concat "\e]7501;state=idle:x=" (make-string 5000 ?a))))))
    (unwind-protect
        (should (null (buffer-local-value 'agent-monitor-osc--pending buf)))
      (kill-buffer buf))))

;;; --- Records ---

(defun agent-monitor-osc-test--report (body)
  (agent-monitor-osc--apply-report (cdr (agent-monitor-osc-parse-body body))))

(ert-deftest agent-monitor-osc-test-records ()
  (with-temp-buffer
    (should (agent-monitor-osc-test--report "state=working:app=codex"))
    (let ((since (plist-get agent-monitor-osc--root :since)))
      ;; Same display: no change, :since kept.
      (should-not (agent-monitor-osc-test--report "state=working:app=codex"))
      (should (equal (plist-get agent-monitor-osc--root :since) since))
      ;; :app is kept when a later report omits it.
      (agent-monitor-osc-test--report "state=done")
      (should (equal (plist-get agent-monitor-osc--root :app) "codex")))
    (agent-monitor-osc-test--report "state=working:id=c1")
    (agent-monitor-osc-test--report "state=working:id=c2")
    (should (agent-monitor-osc-test--report "state=clear:id=c1"))
    (should (equal (mapcar (lambda (c) (plist-get c :id))
                           (agent-monitor-osc-children (current-buffer)))
                   '("c2")))
    ;; idle (start or interrupt) drops children it left behind.
    (should (agent-monitor-osc-test--report "state=idle:app=codex"))
    (should (null agent-monitor-osc--children))
    (agent-monitor-osc-test--report "state=working:id=c3")
    ;; Root clear drops everything.
    (should (agent-monitor-osc-test--report "state=clear"))
    (should (null agent-monitor-osc--root))
    (should (null agent-monitor-osc--children))))

;;; --- Overlay onto sessions ---

(ert-deftest agent-monitor-osc-test-apply-osc ()
  (let ((buf (generate-new-buffer " *osc-test*")))
    (unwind-protect
        (let ((claude (make-agent-monitor-session :type "claude" :status "running"
                                             :vterm-buffer buf))
              (codex (make-agent-monitor-session :type "codex" :status "idle"
                                            :vterm-buffer buf)))
          (with-current-buffer buf
            (agent-monitor-osc-test--report
             (concat "state=blocked:app=claude-code:kind=permission:msg="
                     (agent-monitor-osc-test--b64 "approve Bash: ls"))))
          ;; App matches: overlay.
          (agent-monitor-data-apply-osc claude)
          (should (equal (agent-monitor-session-status claude) "waiting"))
          (should (equal (agent-monitor-session-blocked-kind claude) "permission"))
          (should (equal (agent-monitor-session-activity claude) "approve Bash: ls"))
          (should (agent-monitor-session-reported claude))
          ;; App mismatch: no report for this agent, so running.
          (agent-monitor-data-apply-osc codex)
          (should (equal (agent-monitor-session-status codex) "running"))
          (should-not (agent-monitor-session-reported codex))
          ;; Record cleared: the session falls back to running.
          (with-current-buffer buf (agent-monitor-osc-test--report "state=clear"))
          (agent-monitor-data-apply-osc claude)
          (should (equal (agent-monitor-session-status claude) "running"))
          (should (null (agent-monitor-session-activity claude)))
          (should-not (agent-monitor-session-reported claude)))
      (kill-buffer buf))))

(ert-deftest agent-monitor-osc-test-status-map ()
  (should (equal (mapcar #'agent-monitor-data-osc-status
                         '("working" "blocked" "done" "idle" "error" "weird"))
                 '("busy" "waiting" "done" "idle" "error" "running"))))

;;; --- Mode ---

(ert-deftest agent-monitor-osc-test-mode-waits-for-vterm ()
  ;; vterm is not on `load-path' under -Q; pretend it is installed.
  (should-not (featurep 'vterm))
  (let ((required nil))
    (cl-letf (((symbol-function 'locate-library)
               (lambda (lib &rest _) (and (equal lib "vterm") "/x/vterm.el")))
              ((symbol-function 'require)
               (let ((orig (symbol-function 'require)))
                 (lambda (feature &rest args)
                   (when (eq feature 'vterm) (setq required t))
                   (apply orig feature args)))))
      (unwind-protect
          (progn
            (agent-monitor-osc-mode 1)
            (should agent-monitor-osc-mode)
            (should-not required)
            (should-not (boundp 'vterm-exit-functions))
            (agent-monitor-osc-mode -1)
            (should-not (boundp 'vterm-exit-functions))
            (agent-monitor-osc-mode 1)
            (defalias 'vterm--filter #'ignore)
            (defvar vterm-exit-functions nil)
            (provide 'vterm)
            (should (advice-member-p #'agent-monitor-osc--scan 'vterm--filter))
            (should (memq #'agent-monitor-osc--on-exit vterm-exit-functions)))
        (agent-monitor-osc-mode -1))
      (should-not (advice-member-p #'agent-monitor-osc--scan 'vterm--filter))
      (should-not vterm-exit-functions))))

(provide 'agent-monitor-osc-test)
;;; agent-monitor-osc-test.el ends here
