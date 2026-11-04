;;; windows-performance.el -*- lexical-binding: t; -*-

;; Windows performance settings, loaded conditionally from config.el.

;; On Windows, disable Doom's automatic Git gutter in Dired. Enabling
;; `diff-hl-dired-mode' runs Git status queries when directories are opened
;; or refreshed, and process startup can be costly on Windows.
(remove-hook 'dired-mode-hook #'+vc-gutter-enable-maybe-h)

;; On Windows, disable diff-hl's on-the-fly updates to reduce subprocess
;; work and avoid requiring GNU `diff', which may be absent from exec-path.
;; The gutter shows saved changes and updates on save; Doom's escape,
;; window-switch, and frame-focus hooks also request updates when its cached
;; point or VC state changes.
(remove-hook 'diff-hl-mode-hook #'diff-hl-flydiff-mode)

;; Work around the debounce comparison in the pinned Doom revision on
;; Windows. Doom wraps the previous (point . PLIST) state in another cons,
;; so it never matches the new state. Compare the two states directly to
;; avoid redundant gutter updates on escape, window switch, and frame focus.
(after! diff-hl
  (defun +henrique/vc-gutter-update-h (&rest _)
    "Refresh the vc gutter, but only when point or the file's vc state moved.
Returns nil so it doesn't shadow other `doom-escape-hook' hooks."
    (when-let* (((or (bound-and-true-p diff-hl-mode)
                     (bound-and-true-p diff-hl-dir-mode)))
                ((not (file-remote-p default-directory)))
                (file (buffer-file-name (buffer-base-buffer)))
                ((not (equal +vc-gutter--last-state
                             (setq +vc-gutter--last-state
                                   (cons (point)
                                         (copy-sequence
                                          (symbol-plist
                                           (intern (expand-file-name file)
                                                   vc-file-prop-obarray)))))))))
      (ignore (diff-hl-update))))
  (advice-add '+vc-gutter-update-h :override #'+henrique/vc-gutter-update-h))

;; On Windows, take Doom's magit auto-revert off the frame-focus hook.
;; `+magit-mark-stale-buffers-h' scans buffers and refreshes visible repository
;; buffers, which can run Git repeatedly whenever Emacs regains focus.
;;
;; It stays on `magit-post-refresh-hook', so buffers still refresh after Git
;; operations made from inside Magit, and `+magit-revert-buffer-maybe-h' still
;; handles buffers marked stale when switching to them. Returning from an
;; external Git command no longer forces a VC-state refresh. Doom's file
;; auto-revert remains enabled, but use `vc-refresh-state' or refresh Magit
;; explicitly if external Git changes leave the VC state or gutter stale.
(after! magit
  (remove-hook 'doom-switch-frame-hook #'+magit-mark-stale-buffers-h))

;; On Windows, stop dirvish from starting a batch Emacs for every new Dired
;; buffer, expanded subtree, inserted subdirectory, and `g' revert, because
;; starting Emacs is slow on Windows. `dirvish--dir-data-async' only
;; prefetches `file-attributes', file types, and the VC backend for every
;; file in the directory. The attribute renderer already computes and caches
;; them for visible lines when they are missing, in-process and without a
;; subprocess, like the file attributes in `SPC f f'.
;;
;; Mark the VC backend as unavailable (0), as dirvish does for remote and
;; unversioned directories. That keeps dirvish's VC attributes and VC menu off,
;; matching the removal of `vc-state' in config.el. Call `dirvish-data-for-dir'
;; on the next command loop, as the process sentinel did, so the setup hook
;; and dirvish's TRAMP attribute fetching still run.
(after! dirvish
  (defun +henrique/dirvish-dir-data-a (dir buffer &optional inhibit-setup)
    "Skip dirvish's batch Emacs prefetch of DIR's data for BUFFER.
INHIBIT-SETUP is passed to `dirvish-data-for-dir'."
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (dirvish-prop :vc-backend 0)))
    (run-at-time 0 nil
                 (lambda ()
                   (when (buffer-live-p buffer)
                     (with-current-buffer buffer
                       (dirvish-data-for-dir dir buffer inhibit-setup))))))
  (advice-add 'dirvish--dir-data-async :override #'+henrique/dirvish-dir-data-a))

;; On Windows, answer VC's per-file Git queries with one `git status' call.
;; Opening a file in a Git repository runs `vc-refresh-state' from
;; `find-file-hook', which starts Git four times in a row: `ls-files' to check
;; that the file is tracked, `status' for its state, `rev-parse HEAD' for the
;; revision, and `symbolic-ref HEAD' for the branch shown in the mode line.
;; Each call blocks Emacs while Git starts, and process startup is slow on
;; Windows. `git status --porcelain=v2 --branch' returns all four answers.
;; Cache the state, revision and branch where VC looks for them, so the later
;; queries do not start Git. Remote files, directories, and files inside
;; `.git' use the original check.
(after! vc-git
  (defun +henrique/vc-git-registered-a (fn file)
    "Check whether FILE is tracked by Git and cache its VC state.
Call FN, the original `vc-git-registered', when this cannot decide."
    (let* ((root (and (not (file-remote-p file))
                      (not (file-directory-p file))
                      (executable-find vc-git-program)
                      (vc-git-root file)))
           (name (and root (file-relative-name file root))))
      (if (or (not root)
              (string-match-p "\\(?:\\`\\|/\\)\\.git/" name))
          (funcall fn file)
        (with-temp-buffer
          (let ((default-directory (file-name-as-directory root))
                process-file-side-effects)
            (if (not (vc-git--out-ok "status" "--porcelain=v2" "--branch"
                                     "--no-ahead-behind" "-z"
                                     "--untracked-files" "--ignored"
                                     "--" name))
                (funcall fn file)
              (let ((fields (split-string (buffer-string) "\0" t))
                    codes rev branch tracked)
                (while fields
                  (let ((field (pop fields)))
                    (cond
                     ((string-prefix-p "# branch.oid " field)
                      (setq rev (substring field 13)))
                     ((string-prefix-p "# branch.head " field)
                      (setq branch (substring field 14)))
                     ((string-match "\\`\\([12u]\\) \\(..\\)" field)
                      (setq tracked t)
                      ;; Convert porcelain v2's XY code to the v1 code that
                      ;; `vc-git--git-status-to-vc-state' expects.
                      (push (string-replace "." " " (match-string 2 field))
                            codes)
                      ;; A rename has its original path as the next field.
                      (when (equal (match-string 1 field) "2")
                        (pop fields)))
                     ((string-prefix-p "? " field) (push "??" codes))
                     ((string-prefix-p "! " field) (push "!!" codes)))))
                ;; Without an entry, an existing file is tracked and clean.
                (when (or tracked (and (null codes) (file-exists-p file)))
                  (vc-file-setprop file 'vc-state
                                   (vc-git--git-status-to-vc-state
                                    (nreverse codes)))
                  (unless (equal rev "(initial)")
                    (vc-file-setprop file 'vc-working-revision rev))
                  (unless (equal branch "(detached)")
                    (vc-file-setprop file 'vc-git-symbolic-ref branch))
                  t))))))))
  (advice-add 'vc-git-registered :around #'+henrique/vc-git-registered-a))

;; On Windows, skip the `git status' that VC runs on every save. For Git,
;; `vc-after-save' refreshes the file's state with a blocking `git status'.
;; diff-hl only needs that state to decide whether to diff the file, and it
;; runs its own `git diff' after the save anyway. Do what VC does for
;; VCSes without that refresh: mark an up-to-date file as edited and redraw
;; the mode line from cached data. Other states stay as they are.
;; If a save makes the file identical to the index again, the mode line shows
;; it as edited until the next `vc-refresh-state' (revert, reopen, or a Magit
;; refresh). The diff-hl markers are still correct because they come from the
;; diff. Remote files and other VCSes use the original function.
(defun +henrique/vc-after-save-a (fn)
  "Update the VC state of a saved Git file without starting Git.
Call FN, the original `vc-after-save', for other files."
  (let* ((file buffer-file-name)
         (backend (and file (not (file-remote-p file)) (vc-backend file))))
    (if (not (eq backend 'Git))
        (funcall fn)
      (when (eq (vc-file-getprop file 'vc-state) 'up-to-date)
        (vc-file-setprop file 'vc-state 'edited)
        (vc-mode-line file backend))
      (when (bound-and-true-p vc-dir-buffers)
        (vc-dir-resynch-file file)))))
(advice-add 'vc-after-save :around #'+henrique/vc-after-save-a)

;; On Windows, run Python as `python', not `python3'. Doom's python module
;; switches to `python3' whenever one is on PATH. Python installers for
;; Windows only provide `python.exe', and the `python3.exe' found there is
;; usually the Microsoft Store stub, which only prints "Python was not
;; found". That broke the REPL and showed "was" as the version in the mode
;; line.
(after! python
  (setq python-shell-interpreter "python"))

;; On Windows, prefer Git for Windows' real binary to its cmd/bin wrapper
;; to avoid an extra process launch. Resolve it relative to the Git selected
;; by exec-path, so custom and portable installation locations also work.
;; Leave the existing settings alone if no known native binary is found.
;; VC's absolute Windows path needs a separate setting for remote TRAMP
;; repositories; Magit uses `magit-remote-git-executable' for remote hosts.
(when-let* ((git (executable-find "git"))
            (git-dir (file-name-directory git))
            ((member (downcase (file-name-nondirectory
                               (directory-file-name git-dir)))
                     '("cmd" "bin")))
            (git-root (file-name-directory (directory-file-name git-dir)))
            (git-bin (seq-find
                      #'file-executable-p
                      (mapcar (lambda (path) (expand-file-name path git-root))
                              '("mingw64/bin/git.exe"
                                "mingw32/bin/git.exe"
                                "clangarm64/bin/git.exe")))))
  (setq vc-git-program git-bin)
  (after! magit
    (setq magit-git-executable git-bin)))

;; On Windows, keep auto-save files (#name#) in Doom's cache dir. Doom's
;; transform only matches paths starting with "/", so drive-letter paths fell
;; back to writing #name# next to the file, which made synced folders like
;; OneDrive upload and delete them constantly.
(add-to-list 'auto-save-file-name-transforms
             `("\\`[A-Za-z]:/\\([^/]+/\\)*\\([^/]+\\)\\'"
               ,(file-name-concat auto-save-list-file-prefix "\\2-") sha1)
             t)
