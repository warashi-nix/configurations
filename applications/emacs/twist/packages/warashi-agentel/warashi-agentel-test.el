;;; warashi-agentel-test.el --- agentel の起動まわりのテスト  -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with:
;;   emacs -Q --batch -L . -l warashi-agentel-test.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
;; 起動コマンドが中で読み込むと、差し替えた `agentel-start' が戻されるため。
(require 'agentel)
(require 'warashi-agentel)

(defmacro warashi-agentel-test--capture-start (&rest body)
  "BODY を実行し、`agentel-start' に渡った引数の plist を返す。
`agentel-start' が呼ばれなければ nil を返す。"
  (declare (indent 0))
  `(let ((captured nil))
     (cl-letf (((symbol-function 'agentel-start)
                (lambda (&rest args) (setq captured args))))
       ,@body)
     captured))

(defmacro warashi-agentel-test--with-workspace (bindings &rest body)
  "一時的な専用作業領域を root にして BODY を実行する。
BINDINGS は (ROOT OUTSIDE) で、それぞれ root と領域外のディレクトリに束縛する。"
  (declare (indent 1))
  (let ((root (nth 0 bindings))
        (outside (nth 1 bindings)))
    `(let* ((,root (file-name-as-directory
                    (file-truename (make-temp-file "chelly-workspace-" t))))
            (,outside (file-name-as-directory
                       (file-truename (make-temp-file "chelly-outside-" t))))
            (warashi-chelly-workspace-root ,root))
       (unwind-protect
           (progn ,@body)
         (delete-directory ,root t)
         (delete-directory ,outside t)))))

(defmacro warashi-agentel-test--with-session (bindings &rest body)
  "buffer \"*agentel: test*\" を持つ session を作って BODY を実行する。
BINDINGS は (SESSION BUFFER) で、それぞれ session と buffer に束縛する。"
  (declare (indent 1))
  (let ((session (nth 0 bindings))
        (buffer (nth 1 bindings)))
    `(let* ((,session (agentel-session-create :cwd temporary-file-directory))
            (,buffer (generate-new-buffer "*agentel: test*")))
       (setf (agentel-session-buffer ,session) ,buffer)
       (unwind-protect
           (progn ,@body)
         (agentel-session-remove ,session)
         (kill-buffer ,buffer)))))

;;;; 起動コマンド

(ert-deftest warashi-agentel-test-start-options ()
  "agent と model と effort を渡し、表示せずに default-directory で起動する。"
  (warashi-agentel-test--with-workspace (root _outside)
    (let* ((default-directory root)
           (captured (warashi-agentel-test--capture-start
                       (warashi-agentel--start 'claude "opus" "low"))))
      (should (equal root (plist-get captured :cwd)))
      (should (eq 'claude (plist-get captured :agent)))
      (should (equal "opus" (plist-get captured :model)))
      (should (equal "low" (plist-get captured :effort)))
      ;; 表示しないのは、起動を投げた後に window を取り返されないため。
      (should (plist-member captured :display))
      (should-not (plist-get captured :display)))))

(ert-deftest warashi-agentel-test-start-passes-extra-options ()
  "起動コマンドに足した option はそのまま `agentel-start' に渡す。"
  (warashi-agentel-test--with-workspace (root _outside)
    (let* ((default-directory root)
           (captured (warashi-agentel-test--capture-start
                       (warashi-agentel--start 'claude "opus" "low" :handoff "fix"))))
      (should (equal "fix" (plist-get captured :handoff))))))

(ert-deftest warashi-agentel-test-start-inside-workspace-uses-real-path ()
  "専用領域では alias 経由でも実体のパスで起動する。"
  (warashi-agentel-test--with-workspace (root outside)
    (let* ((clone (expand-file-name "owner/repository/clone/" root))
           (alias (expand-file-name "workspace" outside)))
      (make-directory clone t)
      (make-symbolic-link root alias)
      (dolist (directory (list root clone
                               (expand-file-name "owner/repository/clone/" alias)))
        (let* ((default-directory (file-name-as-directory directory))
               (captured (warashi-agentel-test--capture-start
                           (warashi-agentel--start 'claude "opus" "low"))))
          (should (equal (file-truename default-directory)
                         (plist-get captured :cwd))))))))

(ert-deftest warashi-agentel-test-start-refuses-symlink-escape ()
  "専用領域に見えて実体が外なら、本人の credential で起動しない。"
  (warashi-agentel-test--with-workspace (root outside)
    (let ((escape (expand-file-name "escape" root)))
      (make-symbolic-link outside escape)
      (let ((default-directory (file-name-as-directory escape))
            (started nil))
        (cl-letf (((symbol-function 'agentel-start)
                   (lambda (&rest _) (setq started t))))
          (should-error (warashi-agentel--start 'claude "opus" "low")
                        :type 'user-error))
        ;; 起動後に拒否すると、中身の無い session buffer が残る。
        (should-not started)))))

(ert-deftest warashi-agentel-test-start-refuses-outside-workspace ()
  "専用領域の外では起動しない。agent は専用 runner の中でしか動かさない。"
  (warashi-agentel-test--with-workspace (_root outside)
    (let ((default-directory outside)
          (started nil))
      (cl-letf (((symbol-function 'agentel-start)
                 (lambda (&rest _) (setq started t))))
        (should-error (warashi-agentel--start 'claude "opus" "low")
                      :type 'user-error))
      (should-not started))))

(ert-deftest warashi-agentel-test-start-refuses-remote ()
  "TRAMP 先では起動しない。"
  (let ((default-directory "/ssh:example.invalid:/tmp/")
        (started nil))
    (cl-letf (((symbol-function 'agentel-start)
               (lambda (&rest _) (setq started t))))
      (should-error (warashi-agentel--start 'claude "opus" "low")
                    :type 'user-error))
    (should-not started)))

(ert-deftest warashi-agentel-test-define-claude-variants ()
  "variant ごとにコマンドと eshell 用の関数を定義する。"
  (let ((warashi-agentel-variants nil))
    (warashi-agentel-define-claude-variants
     (warashi-agentel-test-variant "test-model" "high"))
    (should (commandp 'warashi-agentel-claude-warashi-agentel-test-variant))
    (warashi-agentel-test--with-session (session _buffer)
      (let ((args nil))
        (cl-letf (((symbol-function 'warashi-agentel--start)
                   (lambda (&rest a) (setq args a) session)))
          (funcall 'eshell/claude-warashi-agentel-test-variant))
        (should (equal '(claude "test-model" "high") args))
        (cl-letf (((symbol-function 'warashi-agentel--start)
                   (lambda (&rest a) (setq args a) session)))
          (funcall 'warashi-agentel-claude-warashi-agentel-test-variant :handoff "fix"))
        (should (equal '(claude "test-model" "high" :handoff "fix") args))))))

(ert-deftest warashi-agentel-test-no-copilot-variants ()
  "Copilot CLI の variant は定義できない。
agent は専用の chelly でだけ動き、chelly には Copilot CLI が無いため。"
  (should-not (fboundp 'warashi-agentel-define-copilot-variants)))

(ert-deftest warashi-agentel-test-eshell-reports-started-session ()
  "eshell 用の関数は session ではなく、起動した buffer を示す一行を返す。"
  (let ((warashi-agentel-variants nil))
    (warashi-agentel-define-claude-variants
     (warashi-agentel-test-variant "test-model" "high"))
    (warashi-agentel-test--with-session (session _buffer)
      (cl-letf (((symbol-function 'warashi-agentel--start)
                 (lambda (&rest _) session)))
        (should (equal "claude-warashi-agentel-test-variant: started *agentel: test*"
                       (funcall 'eshell/claude-warashi-agentel-test-variant)))))))

;;;; project-switch からの起動

(ert-deftest warashi-agentel-test-variants-registered ()
  "variant は claude の別が付いた名前で定義順に一覧へ載る。"
  (let ((warashi-agentel-variants nil))
    (warashi-agentel-define-claude-variants
     (warashi-agentel-test-first "test-model" "high")
     (warashi-agentel-test-second "test-model" "low"))
    (should (equal
             '(("claude-warashi-agentel-test-first"
                . warashi-agentel-claude-warashi-agentel-test-first)
               ("claude-warashi-agentel-test-second"
                . warashi-agentel-claude-warashi-agentel-test-second))
             warashi-agentel-variants))))

(ert-deftest warashi-agentel-test-variants-not-duplicated ()
  "同じ名前で定義し直しても一覧は増えない。
init.org を評価し直すたびに候補が伸びると選べなくなるため。"
  (let ((warashi-agentel-variants nil))
    (warashi-agentel-define-claude-variants
     (warashi-agentel-test-redefined "test-model" "high"))
    (warashi-agentel-define-claude-variants
     (warashi-agentel-test-redefined "other-model" "low"))
    (should (equal 1 (length warashi-agentel-variants)))))

(ert-deftest warashi-agentel-test-project-switch-starts-and-reopens ()
  "選んだ variant を起動し、同じ project のディスパッチを開き直す。"
  (let ((warashi-agentel-variants
         '(("claude-test" . warashi-agentel-test--variant-command)))
        (started nil)
        (reopened nil)
        (project-current-directory-override "/tmp/warashi-agentel-test/"))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "claude-test"))
              ((symbol-function 'warashi-agentel-test--variant-command)
               (lambda () (setq started t)))
              ((symbol-function 'project-switch-project)
               (lambda (dir) (setq reopened dir))))
      (warashi-agentel-project-switch))
    (should started)
    ;; 起動しただけだと default-directory が元の project に戻り、続けて
    ;; magit を開くのに project を選び直すことになる。
    (should (equal "/tmp/warashi-agentel-test/" reopened))))

(ert-deftest warashi-agentel-test-project-switch-starts-in-selected-project ()
  "ディスパッチから起動すると、選んだ project のディレクトリで起動する。"
  (let ((warashi-agentel-variants
         '(("claude-test" . warashi-agentel-test--variant-command)))
        (started-in nil)
        (default-directory "/tmp/warashi-agentel-test-origin/")
        (project-current-directory-override "/tmp/warashi-agentel-test/"))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "claude-test"))
              ((symbol-function 'warashi-agentel-test--variant-command)
               (lambda () (setq started-in default-directory)))
              ((symbol-function 'project-switch-project) #'ignore))
      (warashi-agentel-project-switch))
    (should (equal "/tmp/warashi-agentel-test/" started-in))))

(ert-deftest warashi-agentel-test-project-switch-outside-dispatch ()
  "ディスパッチ外から呼んだときはメニューを開かない。"
  (let ((warashi-agentel-variants
         '(("claude-test" . warashi-agentel-test--variant-command)))
        (started nil)
        (reopened nil)
        (project-current-directory-override nil))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "claude-test"))
              ((symbol-function 'warashi-agentel-test--variant-command)
               (lambda () (setq started t)))
              ((symbol-function 'project-switch-project)
               (lambda (dir) (setq reopened dir))))
      (warashi-agentel-project-switch))
    (should started)
    (should-not reopened)))

(ert-deftest warashi-agentel-test-project-switch-web-starts-with-web-profile ()
  "Web を引く起動は、variant に web profile を起動 option で渡す。
profile を選ばない起動は profile を渡さない。"
  (let ((warashi-agentel-variants
         '(("claude-test" . warashi-agentel-test--variant-command)))
        (started nil)
        (project-current-directory-override nil))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "claude-test"))
              ((symbol-function 'warashi-agentel-test--variant-command)
               (lambda (&rest options) (setq started (list options)))))
      (warashi-agentel-project-switch-web)
      (should (equal '((:profile "web")) started))
      (let ((current-prefix-arg '(4)))
        (call-interactively #'warashi-agentel-project-switch))
      (should (equal '((:profile "web")) started))
      (call-interactively #'warashi-agentel-project-switch)
      (should (equal '(nil) started)))))

;;;; 横断作業の起動

(defmacro warashi-agentel-test--with-chelly (output &rest body)
  "`__complete' に OUTPUT を返す偽の chelly を exec-path の先頭に置いて BODY を実行する。
cobra と同じく、終わりの報告は stderr に出す。"
  (declare (indent 1))
  `(let* ((bin (make-temp-file "chelly-bin-" t))
          (exec-path (cons bin exec-path)))
     (unwind-protect
         (progn
           (with-temp-file (expand-file-name "chelly" bin)
             (insert "#!/bin/sh\n"
                     "[ \"$*\" = '__complete --handoff ' ] || exit 1\n"
                     "printf '%s' " (shell-quote-argument ,output) "\n"
                     "echo 'Completion ended with directive: ShellCompDirectiveNoFileComp' >&2\n"))
           (set-file-modes (expand-file-name "chelly" bin) #o755)
           ,@body)
       (delete-directory bin t))))

(ert-deftest warashi-agentel-test-handoff-candidates-come-from-chelly-completion ()
  "chelly の --handoff の補完から、名前と参加 repo を返す。"
  (warashi-agentel-test--with-chelly
      "fix\tgithub.com/Warashi/app, github.com/acme/lib\nログイン\tgithub.com/acme/lib\n:4\n"
    (should (equal '(("fix" . "github.com/Warashi/app, github.com/acme/lib")
                     ("ログイン" . "github.com/acme/lib"))
                   (warashi-agentel-handoff-candidates))))
  (warashi-agentel-test--with-chelly ":4\n"
    (should-not (warashi-agentel-handoff-candidates))))

(ert-deftest warashi-agentel-test-handoff-starts-variant-from-brainium ()
  "候補の handoff 名から選ばせ、brainium の clone で variant を起動する。
handoff 名と、それを表す session 名を起動 option で渡す。"
  (warashi-agentel-test--with-workspace (root _outside)
    (let* ((brainium (expand-file-name "github.com/Warashi/brainium/brainium/" root))
           (warashi-agentel-handoff-directory brainium)
           (warashi-agentel-variants
            '(("claude-test" . warashi-agentel-test--variant-command)))
           (offered nil)
           (started nil))
      (make-directory brainium t)
      (cl-letf (((symbol-function 'warashi-agentel-handoff-candidates)
                 (lambda () '(("fix" . "github.com/acme/lib"))))
                ((symbol-function 'completing-read)
                 (lambda (prompt collection _predicate require-match &rest _)
                   (if (string-prefix-p "Handoff" prompt)
                       (progn
                         (setq offered (list (all-completions "" collection)
                                             require-match))
                         "fix")
                     "claude-test")))
                ((symbol-function 'warashi-agentel-test--variant-command)
                 (lambda (&rest options)
                   (setq started (cons default-directory options)))))
        (call-interactively #'warashi-agentel-handoff))
      (should (equal '(("fix") t) offered))
      (should (equal (list brainium :handoff "fix" :project "fix (handoff)")
                     started)))))

(ert-deftest warashi-agentel-test-handoff-with-prefix-starts-with-web-profile ()
  "prefix 引数を付けると、横断作業の session を web profile で起動する。"
  (warashi-agentel-test--with-workspace (root _outside)
    (let* ((brainium (expand-file-name "github.com/Warashi/brainium/brainium/" root))
           (warashi-agentel-handoff-directory brainium)
           (warashi-agentel-variants
            '(("claude-test" . warashi-agentel-test--variant-command)))
           (current-prefix-arg '(4))
           (started nil))
      (make-directory brainium t)
      (cl-letf (((symbol-function 'warashi-agentel-handoff-candidates)
                 (lambda () '(("fix" . "github.com/acme/lib"))))
                ((symbol-function 'completing-read)
                 (lambda (prompt &rest _)
                   (if (string-prefix-p "Handoff" prompt) "fix" "claude-test")))
                ((symbol-function 'warashi-agentel-test--variant-command)
                 (lambda (&rest options) (setq started options))))
        (call-interactively #'warashi-agentel-handoff))
      (should (equal '(:handoff "fix" :project "fix (handoff)" :profile "web")
                     started)))))

(ert-deftest warashi-agentel-test-handoff-without-clones-does-not-ask ()
  "集める clone が無ければ、名前も variant も聞かずに止める。"
  (let ((asked nil))
    (cl-letf (((symbol-function 'warashi-agentel-handoff-candidates) #'ignore)
              ((symbol-function 'completing-read)
               (lambda (&rest _) (setq asked t) "")))
      (should-error (call-interactively #'warashi-agentel-handoff) :type 'user-error))
    (should-not asked)))

(ert-deftest warashi-agentel-test-handoff-requires-name ()
  "handoff 名が空なら起動しない。"
  (let ((started nil))
    (cl-letf (((symbol-function 'warashi-agentel-test--variant-command)
               (lambda (&rest _) (setq started t))))
      (should-error (warashi-agentel-handoff "" #'warashi-agentel-test--variant-command)
                    :type 'user-error))
    (should-not started)))

;;;; 専用 runner への振り分け

(ert-deftest warashi-agentel-test-command-prefix-routes-by-directory ()
  "専用領域の中では専用 runner を使い、外では /resume などでも動かさない。
project の外では session の名前を付けない。"
  (warashi-agentel-test--with-workspace (root outside)
    (should (equal '("chelly" "run" "--")
                   (warashi-agentel-command-prefix (list :cwd root))))
    (should-error (warashi-agentel-command-prefix (list :cwd outside))
                  :type 'user-error)))

(ert-deftest warashi-agentel-test-command-prefix-names-session-after-project ()
  "project の中では、Claude Code の session を project 名で登録させる。
名前は専用 runner の中で agent に渡す。"
  (warashi-agentel-test--with-workspace (root _outside)
    (let ((clone (expand-file-name "repository/clone/" root)))
      (make-directory (expand-file-name ".git" clone) t)
      (unwind-protect
          (progn
            (warashi-chelly-workspace-install-project-name)
            (should (equal '("chelly" "run" "--" "env"
                             "CLAUDE_CODE_SESSION_NAME=repository / clone (chelly)")
                           (warashi-agentel-command-prefix (list :cwd clone)))))
        (advice-remove 'project-name #'warashi-chelly-workspace--project-name)))))

(ert-deftest warashi-agentel-test-command-prefix-collects-handoff-clones ()
  "handoff 名があれば chelly に同じ名前の clone を集めさせ、session を
起動 option の名前で登録させる。"
  (warashi-agentel-test--with-workspace (root _outside)
    (should (equal '("chelly" "--handoff" "fix" "run" "--" "env"
                     "CLAUDE_CODE_SESSION_NAME=fix (handoff)")
                   (warashi-agentel-command-prefix
                    (list :cwd root :handoff "fix" :project "fix (handoff)"))))))

(ert-deftest warashi-agentel-test-command-prefix-selects-profile ()
  "profile があれば、chelly にその agent の profile で起動させる。"
  (warashi-agentel-test--with-workspace (root _outside)
    (should (equal '("chelly" "--profile" "web" "run" "--")
                   (warashi-agentel-command-prefix (list :cwd root :profile "web"))))
    (should (equal '("chelly" "--profile" "web" "--handoff" "fix" "run" "--" "env"
                     "CLAUDE_CODE_SESSION_NAME=fix (handoff)")
                   (warashi-agentel-command-prefix
                    (list :cwd root :profile "web" :handoff "fix"
                          :project "fix (handoff)"))))))

(ert-deftest warashi-agentel-test-command-prefix-refuses-symlink-escape ()
  "/resume など起動コマンドを通らない経路でも、逸脱した path では動かさない。"
  (warashi-agentel-test--with-workspace (root outside)
    (let ((escape (expand-file-name "escape" root)))
      (make-symbolic-link outside escape)
      (should-error (warashi-agentel-command-prefix
                     (list :cwd (file-name-as-directory escape)))
                    :type 'user-error))))

(provide 'warashi-agentel-test)
;;; warashi-agentel-test.el ends here
