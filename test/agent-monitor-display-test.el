;;; agent-monitor-display-test.el --- Tests for where a new terminal is shown  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l ert -l test/agent-monitor-display-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'agent-monitor)
(require 'agent-monitor-resume)

(defmacro agent-monitor-display-test--with-ghostel (&rest body)
  "Run BODY with a fake ghostel whose `ghostel-create' shows its buffer.
Like ghostel, the buffer is shown with `pop-to-buffer' when DISPLAY is
non-nil.  Buffers and windows made by BODY are removed afterwards."
  (declare (indent 0))
  `(let ((agent-monitor-resume-terminal 'ghostel)
         (created nil))
     (provide 'ghostel)
     (unwind-protect
         (cl-letf (((symbol-function 'ghostel-create)
                    (lambda (&optional _name display _identity)
                      (let ((buf (generate-new-buffer "test-ghostel")))
                        (push buf created)
                        (when display (pop-to-buffer buf display))
                        buf))))
           (delete-other-windows)
           (switch-to-buffer (get-buffer-create "*agent-monitor*"))
           ,@body)
       (setq features (delq 'ghostel features))
       (delete-other-windows)
       (mapc #'kill-buffer created)
       (dolist (name '("*agent-monitor*" "term-a" "term-b"))
         (when (get-buffer name) (kill-buffer name))))))

(defun agent-monitor-display-test--dashboard (&rest buffers)
  "Fill *agent-monitor* with a header and one card per terminal in BUFFERS."
  (with-current-buffer "*agent-monitor*"
    (erase-buffer)
    (insert "header\n")
    (dolist (b buffers)
      (let ((start (point)))
        (insert (format "card %s\n" (buffer-name b)))
        (put-text-property start (point) 'agent-monitor-session
                           (make-agent-monitor-session :type "claude" :vterm-buffer b))))))

(defun agent-monitor-display-test--split (buffer)
  "Show BUFFER in a new window below the selected one and return it."
  (let ((w (split-window)))
    (set-window-buffer w buffer)
    w))

(ert-deftest agent-monitor-display-test-actions ()
  (should-not (agent-monitor-resume--display-action 'other-window))
  (should (equal (agent-monitor-resume--display-action 'same-window)
                 '((display-buffer-same-window))))
  (should (equal (agent-monitor-resume--display-action 'below)
                 '((display-buffer-in-direction) (direction . below))))
  (should (equal (agent-monitor-resume--display-action 'right)
                 '((display-buffer-in-direction) (direction . right))))
  (should (equal (agent-monitor-resume--display-action 'new-frame)
                 '((display-buffer-pop-up-frame))))
  (let ((custom '((display-buffer-in-side-window) (side . right))))
    (should (eq (agent-monitor-resume--display-action custom) custom))))

(ert-deftest agent-monitor-display-test-card-window ()
  (agent-monitor-display-test--with-ghostel
    (let* ((a (get-buffer-create "term-a"))
           (b (get-buffer-create "term-b"))
           (wa (agent-monitor-display-test--split a))
           (wb (agent-monitor-display-test--split b)))
      (agent-monitor-display-test--dashboard a b)
      ;; Point on the header: the top card.
      (goto-char (point-min))
      (should (eq (agent-monitor-resume--card-window) wa))
      ;; Point on the second card.
      (forward-line 2)
      (should (eq (agent-monitor-resume--card-window) wb))
      ;; Its terminal is not shown: nil, not the top card's window.
      (delete-window wb)
      (should-not (agent-monitor-resume--card-window))
      ;; No cards.
      (agent-monitor-display-test--dashboard)
      (should-not (agent-monitor-resume--card-window)))))

(ert-deftest agent-monitor-display-test-card-last-window ()
  ;; A card whose terminal is hidden: the window that last showed it.
  (agent-monitor-display-test--with-ghostel
    (let* ((a (get-buffer-create "term-a"))
           (b (get-buffer-create "term-b"))
           (w (agent-monitor-display-test--split a))
           (record (lambda (window)
                     (with-current-buffer b
                       (setq agent-monitor-data--last-window window)))))
      (agent-monitor-display-test--dashboard a b)
      (goto-char (point-min))
      (forward-line 2)
      (funcall record w)
      (should (eq (agent-monitor-resume--card-window) w))
      ;; Not the window that shows the dashboard now.
      (funcall record (selected-window))
      (should-not (agent-monitor-resume--card-window))
      ;; Not a window dedicated to its buffer.
      (funcall record w)
      (set-window-dedicated-p w t)
      (should-not (agent-monitor-resume--card-window))
      (set-window-dedicated-p w nil)
      (should (eq (agent-monitor-resume--card-window) w))
      ;; Not a deleted window.
      (delete-window w)
      (should-not (agent-monitor-resume--card-window)))))

(ert-deftest agent-monitor-display-test-same-card-window-twice ()
  ;; The first terminal replaces the card's; the second one opened from
  ;; the same card goes to the same window, not to another one.
  (agent-monitor-display-test--with-ghostel
    (let* ((agent-monitor-resume-display 'same-card-window)
           (agent-monitor-resume-select nil)
           (origin (selected-window))
           (a (get-buffer-create "term-a"))
           (wa (agent-monitor-display-test--split a)))
      (agent-monitor-display-test--dashboard a)
      (agent-monitor-data--track-windows a)
      (goto-char (point-min))
      (let* ((first (agent-monitor-resume--open-terminal))
             (second (agent-monitor-resume--open-terminal)))
        (should (eq (window-buffer wa) second))
        (should (= (length (window-list)) 2))
        (should (eq (selected-window) origin))
        ;; The first one's window is recorded although no card showed it.
        (should (eq (agent-monitor-data-last-window first) wa))))))

(ert-deftest agent-monitor-display-test-same-card-window ()
  (dolist (select '(nil t))
    (agent-monitor-display-test--with-ghostel
      (let* ((agent-monitor-resume-display 'same-card-window)
             (agent-monitor-resume-select select)
             (origin (selected-window))
             (a (get-buffer-create "term-a"))
             (wa (agent-monitor-display-test--split a))
             (dir (file-name-as-directory temporary-file-directory)))
        (with-current-buffer a (setq default-directory "/"))
        (agent-monitor-display-test--dashboard a)
        (goto-char (point-min))
        (let ((buf (let ((default-directory dir))
                     (agent-monitor-resume--open-terminal))))
          (should (eq (window-buffer wa) buf))
          (should (= (length (window-list)) 2))
          ;; It starts in the chosen directory, not the card's.
          (should (equal (buffer-local-value 'default-directory buf) dir))
          (should (equal (buffer-local-value 'default-directory a) "/"))
          (should (eq (selected-window) (if select wa origin))))))))

(ert-deftest agent-monitor-display-test-same-card-window-fallback ()
  ;; Without a shown card terminal, another window as for `other-window'.
  (agent-monitor-display-test--with-ghostel
    (let ((agent-monitor-resume-display 'same-card-window)
          (agent-monitor-resume-select nil)
          (origin (selected-window)))
      (agent-monitor-display-test--dashboard (get-buffer-create "term-a"))
      (let* ((buf (agent-monitor-resume--open-terminal))
             (w (get-buffer-window buf)))
        (should w)
        (should-not (eq w origin))
        (should (eq (selected-window) origin))))))

(ert-deftest agent-monitor-display-test-other-window-and-same-window ()
  (agent-monitor-display-test--with-ghostel
    (let ((agent-monitor-resume-display 'other-window)
          (agent-monitor-resume-select t)
          (origin (selected-window)))
      (let ((buf (agent-monitor-resume--open-terminal)))
        (should-not (eq (get-buffer-window buf) origin))
        (should (eq (window-buffer (selected-window)) buf)))))
  ;; `same-window' replaces the dashboard whatever the select option says.
  (agent-monitor-display-test--with-ghostel
    (let ((agent-monitor-resume-display 'same-window)
          (agent-monitor-resume-select nil)
          (origin (selected-window)))
      (let ((buf (agent-monitor-resume--open-terminal)))
        (should (eq (window-buffer origin) buf))
        (should (eq (selected-window) origin))
        (should (= (length (window-list)) 1))))))

(ert-deftest agent-monitor-display-test-below-overrides-alist ()
  ;; `below' wins over a `display-buffer-alist' rule for the terminal.
  (agent-monitor-display-test--with-ghostel
    (let ((agent-monitor-resume-display 'below)
          (agent-monitor-resume-select nil)
          (display-buffer-alist '(("\\`test-ghostel" (display-buffer-same-window))))
          (origin (selected-window)))
      (let* ((buf (agent-monitor-resume--open-terminal))
             (w (get-buffer-window buf)))
        (should w)
        (should-not (eq w origin))
        (should (eq (window-buffer origin) (get-buffer "*agent-monitor*")))
        (should (> (cadr (window-edges w)) (cadr (window-edges origin))))
        (should (eq (selected-window) origin))))))

(ert-deftest agent-monitor-display-test-vterm-unchanged ()
  ;; vterm ignores both options and opens in another window.
  (let ((agent-monitor-resume-terminal 'vterm)
        (agent-monitor-resume-display 'same-window)
        called)
    (provide 'vterm)
    (unwind-protect
        (cl-letf (((symbol-function 'vterm-other-window)
                   (lambda (&rest args) (setq called args) 'vterm-buffer)))
          (should (eq (agent-monitor-resume--open-terminal) 'vterm-buffer))
          (should (equal called '(t))))
      (setq features (delq 'vterm features)))))

;;; agent-monitor-display-test.el ends here
