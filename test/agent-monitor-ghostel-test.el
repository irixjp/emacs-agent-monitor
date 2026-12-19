;;; agent-monitor-ghostel-test.el --- Tests for agents in ghostel buffers  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-ghostel-test.el -f ert-run-tests-batch-and-exit
;;
;; ghostel is not loaded: its native module cannot run in batch.  A stand-in
;; `ghostel-mode' and `ghostel-program-status' hold records in the form
;; ghostel keeps them (symbols for state and kind, ID "" for the root,
;; most recently updated first).

;;; Code:

(require 'ert)
(require 'agent-monitor)

(define-derived-mode ghostel-mode fundamental-mode "Ghostel"
  "Stand-in for ghostel's major mode.")

(defvar-local ghostel-program-status nil)
(defvar-local ghostel--process nil)
(defvar-local ghostel--pid nil)

(defmacro agent-monitor-ghostel-test--with-buffer (var &rest body)
  "Run BODY with VAR bound to a fresh stand-in ghostel buffer."
  (declare (indent 1))
  `(let ((,var (generate-new-buffer "ghostel-test")))
     (unwind-protect
         (progn (with-current-buffer ,var (ghostel-mode)) ,@body)
       (kill-buffer ,var))))

(defun agent-monitor-ghostel-test--set (id record)
  "Set record ID to RECORD as ghostel does, then run the change function."
  (let ((old (cdr (assoc id ghostel-program-status))))
    (setq ghostel-program-status
          (cons (cons id record) (assoc-delete-all id ghostel-program-status)))
    (agent-monitor-osc--ghostel-change id old record)))

(defun agent-monitor-ghostel-test--remove (id)
  "Remove record ID as ghostel does, then run the change function."
  (let ((old (cdr (assoc id ghostel-program-status))))
    (setq ghostel-program-status (assoc-delete-all id ghostel-program-status))
    (agent-monitor-osc--ghostel-change id old nil)))

;;; --- Status records ---

(ert-deftest agent-monitor-ghostel-test-root-record ()
  (agent-monitor-ghostel-test--with-buffer buf
    (let (changed)
      (let ((agent-monitor-osc-change-functions (list (lambda (b) (push b changed)))))
        (with-current-buffer buf
          (agent-monitor-ghostel-test--set
           "" '(:state blocked :kind permission :app "claude-code"
                       :title "my task" :msg "approve Bash: ls"))))
      (should (equal changed (list buf))))
    (let ((root (agent-monitor-osc-state buf)))
      (should (equal (plist-get root :state) "blocked"))
      (should (equal (plist-get root :kind) "permission"))
      (should (equal (plist-get root :app) "claude-code"))
      (should (equal (plist-get root :title) "my task"))
      (should (equal (plist-get root :msg) "approve Bash: ls"))
      (should (numberp (plist-get root :since))))))

(ert-deftest agent-monitor-ghostel-test-since-app-and-title-kept ()
  (agent-monitor-ghostel-test--with-buffer buf
    (with-current-buffer buf
      (agent-monitor-ghostel-test--set "" '(:state working :app "codex" :title "t"))
      (let ((since (plist-get (agent-monitor-osc-state buf) :since)))
        ;; Same state, no app or title: :since, app and title are kept.
        (agent-monitor-ghostel-test--set "" '(:state working :progress 40))
        (let ((root (agent-monitor-osc-state buf)))
          (should (equal (plist-get root :since) since))
          (should (equal (plist-get root :app) "codex"))
          (should (equal (plist-get root :title) "t"))
          (should (equal (plist-get root :progress) 40))))
      ;; A new state starts a new :since.
      (agent-monitor-ghostel-test--set "" '(:state done))
      (should (equal (plist-get (agent-monitor-osc-state buf) :state) "done"))
      (should (equal (plist-get (cdr (assoc "" agent-monitor-osc--ghostel-memo)) :state)
                     'done)))))

(ert-deftest agent-monitor-ghostel-test-records-before-the-hook ()
  ;; Reports that arrived before the mode was on still show, without :since.
  (agent-monitor-ghostel-test--with-buffer buf
    (with-current-buffer buf
      (setq ghostel-program-status
            '(("c1" :state working :title "sub")
              ("" :state working :app "claude-code"))))
    (let ((root (agent-monitor-osc-state buf)))
      (should (equal (plist-get root :state) "working"))
      (should (null (plist-get root :since))))
    (should (equal (mapcar (lambda (c) (plist-get c :id)) (agent-monitor-osc-children buf))
                   '("c1")))))

(ert-deftest agent-monitor-ghostel-test-children ()
  (agent-monitor-ghostel-test--with-buffer buf
    (with-current-buffer buf
      (agent-monitor-ghostel-test--set "" '(:state working :app "claude-code"))
      (agent-monitor-ghostel-test--set "c1" '(:state working :title "one"))
      (agent-monitor-ghostel-test--set "c2" '(:state working :title "two"))
      ;; An update moves c1 to the front in ghostel; arrival order stays.
      (agent-monitor-ghostel-test--set "c1" '(:state done :title "one")))
    (let ((children (agent-monitor-osc-children buf)))
      (should (equal (mapcar (lambda (c) (plist-get c :id)) children) '("c1" "c2")))
      (should (equal (plist-get (car children) :state) "done")))
    (with-current-buffer buf (agent-monitor-ghostel-test--remove "c1"))
    (should (equal (mapcar (lambda (c) (plist-get c :id)) (agent-monitor-osc-children buf))
                   '("c2")))
    ;; idle leaves the children it finds behind; a later child shows.
    (with-current-buffer buf
      (agent-monitor-ghostel-test--set "" '(:state idle))
      (should (null (agent-monitor-osc-children buf)))
      (agent-monitor-ghostel-test--set "c3" '(:state working)))
    (should (equal (mapcar (lambda (c) (plist-get c :id)) (agent-monitor-osc-children buf))
                   '("c3")))
    ;; Root removed: no state.
    (with-current-buffer buf (agent-monitor-ghostel-test--remove ""))
    (should (null (agent-monitor-osc-state buf)))))

(ert-deftest agent-monitor-ghostel-test-display-text ()
  (agent-monitor-ghostel-test--with-buffer buf
    (with-current-buffer buf
      (agent-monitor-ghostel-test--set "" '(:state working :msg "  a‮b  ")))
    (should (equal (plist-get (agent-monitor-osc-state buf) :msg) "ab"))))

(ert-deftest agent-monitor-ghostel-test-apply-osc ()
  (agent-monitor-ghostel-test--with-buffer buf
    (let ((claude (make-agent-monitor-session :type "claude" :vterm-buffer buf))
          (codex (make-agent-monitor-session :type "codex" :vterm-buffer buf)))
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set "" '(:state done :app "claude-code")))
      (agent-monitor-data-apply-osc claude)
      (should (equal (agent-monitor-session-status claude) "done"))
      (should (agent-monitor-session-reported claude))
      ;; App mismatch: running.
      (agent-monitor-data-apply-osc codex)
      (should (equal (agent-monitor-session-status codex) "running"))
      ;; ghostel acknowledges done as idle once the buffer is looked at.
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set "" '(:state idle :app "claude-code")))
      (agent-monitor-data-apply-osc claude)
      (should (equal (agent-monitor-session-status claude) "idle")))))

(ert-deftest agent-monitor-ghostel-test-apply-osc-title ()
  ;; agy reports its conversation title on the root record, as recorded
  ;; with agy 1.5.32.
  (agent-monitor-ghostel-test--with-buffer buf
    (let ((agy (make-agent-monitor-session :type "agy" :vterm-buffer buf
                                           :title "from the database")))
      ;; No title reported yet: the title read from the data stays.
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set "" '(:state working :app "antigravity")))
      (agent-monitor-data-apply-osc agy)
      (should (equal (agent-monitor-session-title agy) "from the database"))
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set
         "" '(:state working :app "antigravity" :title "Print Integers")))
      (agent-monitor-data-apply-osc agy)
      (should (equal (agent-monitor-session-title agy) "Print Integers"))
      ;; A later report without a title keeps it, and so does the data
      ;; read again before the report is applied.
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set "" '(:state idle :app "antigravity")))
      (setf (agent-monitor-session-title agy) "from the database")
      (agent-monitor-data-apply-osc agy)
      (should (equal (agent-monitor-session-title agy) "Print Integers")))))

(ert-deftest agent-monitor-ghostel-test-apply-osc-agy-reply ()
  ;; agy reports the first line of its reply on `done', as recorded with
  ;; agy 1.5.32; ghostel turns `done' into `idle' without the message.
  (agent-monitor-ghostel-test--with-buffer buf
    (let ((agy (make-agent-monitor-session :type "agy" :vterm-buffer buf)))
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set
         "" '(:state blocked :kind auth :app "antigravity" :msg "Sign in required")))
      (agent-monitor-data-apply-osc agy)
      (should (equal (agent-monitor-session-activity agy) "Sign in required"))
      (should-not (agent-monitor-session-last-reply agy))
      ;; done: the message is the reply, not what agy is doing.
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set
         "" '(:state done :app "antigravity" :title "t" :msg "1")))
      (agent-monitor-data-apply-osc agy)
      (should (equal (agent-monitor-session-last-reply agy) "1"))
      (should-not (agent-monitor-session-activity agy))
      ;; ghostel's acknowledgement: idle with only the app and the title.
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set
         "" '(:state idle :app "antigravity" :title "t")))
      (agent-monitor-data-apply-osc agy)
      (should (equal (agent-monitor-session-status agy) "idle"))
      (should (equal (agent-monitor-session-last-reply agy) "1"))
      ;; A new session object, as after a full collection, gets it too.
      (let ((fresh (make-agent-monitor-session :type "agy" :vterm-buffer buf)))
        (agent-monitor-data-apply-osc fresh)
        (should (equal (agent-monitor-session-last-reply fresh) "1")))
      ;; The next turn's done replaces it.
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set "" '(:state working :app "antigravity"))
        (agent-monitor-ghostel-test--set "" '(:state done :app "antigravity" :msg "ok")))
      (agent-monitor-data-apply-osc agy)
      (should (equal (agent-monitor-session-last-reply agy) "ok")))))

(ert-deftest agent-monitor-ghostel-test-apply-osc-claude-done-msg ()
  ;; For other agents a message on done stays what they report.
  (agent-monitor-ghostel-test--with-buffer buf
    (let ((claude (make-agent-monitor-session :type "claude" :vterm-buffer buf
                                              :last-reply "from the transcript")))
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set
         "" '(:state done :app "claude-code" :msg "finished")))
      (agent-monitor-data-apply-osc claude)
      (should (equal (agent-monitor-session-activity claude) "finished"))
      (should (equal (agent-monitor-session-last-reply claude) "from the transcript")))))

(ert-deftest agent-monitor-ghostel-test-apply-osc-title-other-app ()
  (agent-monitor-ghostel-test--with-buffer buf
    (let ((agy (make-agent-monitor-session :type "agy" :vterm-buffer buf
                                           :title "from the database")))
      ;; A title from another agent's report does not apply.
      (with-current-buffer buf
        (agent-monitor-ghostel-test--set
         "" '(:state working :app "claude-code" :title "not agy's")))
      (agent-monitor-data-apply-osc agy)
      (should (equal (agent-monitor-session-title agy) "from the database")))))

;;; --- Mode ---

(ert-deftest agent-monitor-ghostel-test-mode-waits-for-ghostel ()
  (should-not (featurep 'ghostel-status))
  (should-not (boundp 'ghostel-program-status-functions))
  (cl-letf (((symbol-function 'locate-library)
             (lambda (lib &rest _) (and (equal lib "ghostel") "/x/ghostel.el"))))
    (unwind-protect
        (progn
          (agent-monitor-osc-mode 1)
          (should agent-monitor-osc-mode)
          ;; Not loaded yet: the hook must stay unbound for ghostel's defcustom.
          (should-not (boundp 'ghostel-program-status-functions))
          (agent-monitor-osc-mode -1)
          (should-not (boundp 'ghostel-program-status-functions))
          (agent-monitor-osc-mode 1)
          (defvar ghostel-program-status-functions '(ghostel-status-mode-line))
          (provide 'ghostel-status)
          (should (equal ghostel-program-status-functions
                         '(agent-monitor-osc--ghostel-change ghostel-status-mode-line))))
      (agent-monitor-osc-mode -1))
    (should (equal ghostel-program-status-functions '(ghostel-status-mode-line)))))

;;; --- Finding and typing into ghostel buffers ---

(ert-deftest agent-monitor-ghostel-test-terminal-pid ()
  (agent-monitor-ghostel-test--with-buffer buf
    (let ((proc (make-pipe-process :name "ghostel-test-pipe" :noquery t)))
      (unwind-protect
          (progn
            (with-current-buffer buf
              (setq ghostel--process proc
                    ghostel--pid 4242))
            (should (equal (agent-monitor-data--terminal-pid buf) 4242))
            (should (eq (gethash 4242 (agent-monitor-data--get-terminal-buffers)) buf))
            (delete-process proc)
            (should (null (agent-monitor-data--terminal-pid buf))))
        (when (process-live-p proc) (delete-process proc))))))

(ert-deftest agent-monitor-ghostel-test-send ()
  (agent-monitor-ghostel-test--with-buffer buf
    (let ((agent-monitor-data-send-enter-delay 0)
          sent)
      (cl-letf (((symbol-function 'ghostel-paste-string)
                 (lambda (s) (push (list (current-buffer) :paste s) sent)))
                ((symbol-function 'ghostel-send-string)
                 (lambda (s) (push (list (current-buffer) :type s) sent)))
                ((symbol-function 'ghostel-send-key)
                 (lambda (k) (push (list (current-buffer) :key k) sent))))
        (agent-monitor-data-send buf "a\nb" t)
        (agent-monitor-data-send buf "claude --resume x"))
      (should (equal (nreverse sent)
                     `((,buf :paste "a\nb") (,buf :key "return")
                       (,buf :type "claude --resume x") (,buf :key "return")))))))

(ert-deftest agent-monitor-ghostel-test-send-delayed-enter-and-escape ()
  (agent-monitor-ghostel-test--with-buffer buf
    (let ((agent-monitor-data-send-enter-delay 0.2)
          sent timers)
      (cl-letf (((symbol-function 'ghostel-paste-string)
                 (lambda (s) (push (list :paste s) sent)))
                ((symbol-function 'ghostel-send-key)
                 (lambda (k) (push (list :key k (current-buffer)) sent)))
                ((symbol-function 'run-at-time)
                 (lambda (delay _repeat fn &rest args) (push (list delay fn args) timers))))
        ;; ESC in a paste is replaced; Enter follows later.
        (agent-monitor-data-send buf "a\e[201~b" t)
        (should (equal sent '((:paste "a␛[201~b"))))
        (should (equal (car (car timers)) 0.2))
        (apply (nth 1 (car timers)) (nth 2 (car timers)))
        (should (equal (car sent) (list :key "return" buf)))
        (agent-monitor-data-send-escape buf)
        (should (equal (car sent) (list :key "escape" buf)))))))

(provide 'agent-monitor-ghostel-test)
;;; agent-monitor-ghostel-test.el ends here
