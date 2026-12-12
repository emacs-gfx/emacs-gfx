;;; egaf-async.el --- Non-blocking subprocesses, async loaders & scoped resources -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Asynchronous execution, run-to-completion subprocesses (with JSON output,
;; stderr capture, timeout, and cancellation), and Scope-owned reactive
;; Resources for EGAF applications.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf-signal)


(define-error 'egaf-async-error "Invalid EGAF asynchronous operation" 'egaf-reactive-error)
(define-error 'egaf-async-timeout "EGAF asynchronous operation timed out" 'egaf-async-error)
(define-error 'egaf-async-cancelled "EGAF asynchronous operation was cancelled" 'egaf-async-error)

(cl-defstruct (egaf--async (:constructor egaf--async-create)) start)

(defun egaf-async (start)
  "Describe a lazy asynchronous loader using START.
Return this value from a Resource loader or Data source operation.  START
receives RESOLVE and REJECT functions and may return a zero-argument cancel
function.  It starts work without blocking and completes once: RESOLVE takes
the ordinary loader result; REJECT takes Emacs condition data.  Returning nil
means the work cannot be cancelled, but obsolete completion is still ignored.
The owning Resource or Controller starts and releases the operation; this is
not a standalone promise.  Native timers and processes may call completion
functions later on the Emacs thread."
  (unless (functionp start)
    (signal 'wrong-type-argument (list 'functionp start)))
  (egaf--async-create :start start))

(cl-defstruct (egaf--load-task (:constructor egaf--load-task-create))
  scope success failure discard timeout timer cancel
  (pending-p t) completed-p aborted-p)

(defun egaf--load-check-timeout (timeout)
  "Require nil or a positive number of seconds for TIMEOUT."
  (unless (or (null timeout) (and (numberp timeout) (> timeout 0)))
    (signal 'egaf-async-error (list "Timeout must be nil or positive seconds" timeout))))

(defun egaf--load-release (task)
  "Release TASK's timer, cancellation handle and consumer closures."
  (when-let* ((timer (egaf--load-task-timer task))) (cancel-timer timer))
  (setf (egaf--load-task-timer task) nil
        (egaf--load-task-cancel task) nil
        (egaf--load-task-scope task) nil
        (egaf--load-task-success task) nil
        (egaf--load-task-failure task) nil))

(defun egaf--load-deliver (task result condition)
  "Deliver TASK's first RESULT or CONDITION, ignoring later completions."
  (unless (egaf--load-task-completed-p task)
    (setf (egaf--load-task-completed-p task) t)
    (if (not (egaf--load-task-pending-p task))
        (when (and (not condition) (egaf--load-task-discard task))
          (funcall (egaf--load-task-discard task) result))
      (let ((scope (egaf--load-task-scope task))
            (callback (if condition (egaf--load-task-failure task)
                        (egaf--load-task-success task))))
        (setf (egaf--load-task-pending-p task) nil)
        (egaf--load-release task)
        (egaf-scope-run scope (lambda () (funcall callback (or condition result))))
        t))))

(defun egaf--load-abort (task &optional condition)
  "Invalidate TASK and cancel its external work once.
When CONDITION is present, notify its consumer after invalidating the task.
Without CONDITION, cancellation is silent (replacement or owner disposal)."
  (when (and task (egaf--load-task-pending-p task))
    (let ((cancel (egaf--load-task-cancel task))
          (scope (egaf--load-task-scope task))
          (failure (egaf--load-task-failure task)))
      (setf (egaf--load-task-pending-p task) nil
            (egaf--load-task-aborted-p task) t)
      (egaf--load-release task)
      (unwind-protect
          (when cancel (funcall cancel))
        (when condition
          (egaf-scope-run scope (lambda () (funcall failure condition))))))
    t))

(defun egaf--load-start (task loader)
  "Call LOADER, then finish or start its asynchronous result for TASK.
Consumer publication errors are outside the loader error boundary."
  (when (egaf--load-task-pending-p task)
    (let (result condition)
      (condition-case err
          (setq result (egaf-scope-run (egaf--load-task-scope task) loader))
        ((error quit) (setq condition err)))
      (cond
       (condition (egaf--load-deliver task nil condition))
       ((not (egaf--async-p result)) (egaf--load-deliver task result nil))
       ((egaf--load-task-pending-p task)
        (let ((resolve (lambda (value) (egaf--load-deliver task value nil)))
              (reject
               (lambda (error-data)
                 (unless (and (consp error-data) (symbolp (car error-data))
                              (proper-list-p (cdr error-data)))
                   (setq error-data
                         (list 'egaf-async-error "Rejection must be condition data" error-data)))
                 (egaf--load-deliver task nil error-data)))
              cancel)
          (when-let* ((timeout (egaf--load-task-timeout task)))
            (setf (egaf--load-task-timer task)
                  (run-at-time timeout nil #'egaf--load-abort task
                               (list 'egaf-async-timeout timeout))))
          (condition-case err
              (setq cancel
                    (egaf-scope-run
                     (egaf--load-task-scope task)
                     (lambda () (funcall (egaf--async-start result) resolve reject))))
            ((error quit)
             (if (egaf--load-task-completed-p task)
                 (signal (car err) (cdr err))
               (funcall reject err))))
          (unless (or (null cancel) (functionp cancel))
            (let ((err (list 'egaf-async-error "START must return a cancellation function or nil" cancel)))
              (if (egaf--load-task-completed-p task)
                  (signal (car err) (cdr err))
                (funcall reject err))))
          (when (functionp cancel)
            (cond
             ((egaf--load-task-pending-p task)
              (setf (egaf--load-task-cancel task) cancel))
             ((egaf--load-task-aborted-p task) (funcall cancel)))))))))
  task)




(defvar egaf--render-phase-p)
(defvar egaf--observer)

(defvar egaf-current-target-node nil
  "Active execution node (`nil', `\"local\"', or Mesh host) for subprocesses.")

(defvar egaf-remote-process-runner nil
  "Optional runner routing `egaf-process-run' to a remote Mesh node.")

(cl-defstruct (egaf-process--job (:constructor egaf-process--job-create)
                                 (:copier nil))
  "One run-to-completion subprocess and its pending settlement."
  name process timer deferred stdout stderr callback output settled cancel-fn)

(defun egaf-process--kill-streams (job)
  "Kill JOB's stream buffers."
  (dolist (buffer (list (egaf-process--job-stdout job)
                        (egaf-process--job-stderr job)))
    (when (buffer-live-p buffer)
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buffer)))))

(defun egaf-process--text (buffer)
  "Return BUFFER's text, or an empty string when it is gone."
  (if (buffer-live-p buffer)
      (with-current-buffer buffer
        (buffer-substring-no-properties (point-min) (point-max)))
    ""))

(defun egaf-process--decode (text output)
  "Decode TEXT as the OUTPUT kind `string' or `json'."
  (if (eq output 'json)
      (let ((trimmed (string-trim text)))
        (unless (string-empty-p trimmed)
          (condition-case nil
              (json-parse-string trimmed
                                 :object-type 'plist
                                 :array-type 'list
                                 :null-object nil
                                 :false-object :false)
            (error nil))))
    text))

(defun egaf-process--deliver (job result)
  "Settle JOB with RESULT and run its callback, at most once.
When an asynchronous process sentinel or timer fires re-entrantly during an
active EGAF render or reactive tracking pass, defer delivery to the next
event-loop turn so CALLBACK never inherits `egaf--render-phase-p' or
`egaf--observer'."
  (unless (egaf-process--job-settled job)
    (if (or (bound-and-true-p egaf--render-phase-p)
            (bound-and-true-p egaf--observer))
        (unless (egaf-process--job-deferred job)
          (setf (egaf-process--job-deferred job)
                (run-at-time 0 nil
                             (lambda ()
                               (setf (egaf-process--job-deferred job) nil)
                               (egaf-process--deliver job result)))))
      (setf (egaf-process--job-settled job) t)
      (when-let* ((timer (egaf-process--job-timer job)))
        (cancel-timer timer))
      (when-let* ((deferred (egaf-process--job-deferred job)))
        (cancel-timer deferred)
        (setf (egaf-process--job-deferred job) nil))
      (when-let* ((callback (egaf-process--job-callback job)))
        (funcall callback result)))))

(defun egaf-process--settle (job process)
  "Read the result of exited PROCESS and settle JOB."
  (let ((stderr (egaf-process--job-stderr job)))
    (unless (egaf-process--job-settled job)
      (while (accept-process-output process 0))
      (let ((pipe (and (buffer-live-p stderr) (get-buffer-process stderr))))
        (while (and pipe (accept-process-output pipe 0)))))
    (let ((output (egaf-process--text (egaf-process--job-stdout job)))
          (errors (egaf-process--text stderr)))
      (egaf-process--kill-streams job)
      ;; Draining may have run the timeout, which already settled the job.
      (egaf-process--deliver
       job (list :status (process-status process)
                 :exit (process-exit-status process)
                 :output (egaf-process--decode output (egaf-process--job-output job))
                 :stderr errors)))))

(defun egaf-process--expire (job timeout)
  "Settle JOB as timed out after TIMEOUT seconds and stop its process."
  (let ((process (egaf-process--job-process job))
        (cancel-fn (egaf-process--job-cancel-fn job)))
    (egaf-process--deliver
     job (list :status 'timeout
               :message (format "%s timed out after %ss"
                                (egaf-process--job-name job) timeout)
               :stderr (egaf-process--text (egaf-process--job-stderr job))))
    (when (functionp cancel-fn)
      (ignore-errors (funcall cancel-fn)))
    (when (process-live-p process)
      (delete-process process))))

(cl-defun egaf-process-run (command &key callback timeout environment directory
                                    (output 'string) (coding 'utf-8-unix) name node)
  "Run COMMAND, a list of a program and its arguments, and return a job.
When NODE (or `egaf-current-target-node') names a remote Mesh host and
`egaf-remote-process-runner' is bound, executes COMMAND asynchronously on NODE.
CALLBACK receives one result plist when the job settles, never before this
function returns and never after `egaf-process-cancel':
  :status  `exit', `signal', `timeout' or `failed' (the program did not start)
  :exit    the exit code or signal number, for `exit' and `signal'
  :output  stdout as a string, or with OUTPUT `json' its parsed value
           (objects as plists, arrays as lists, null as nil, false as
           :false), nil when it is empty or not valid JSON
  :stderr  the complete standard error text
  :message a description, for `timeout' and `failed'.
TIMEOUT, in seconds, stops the process and settles the job as `timeout'.
ENVIRONMENT is a list of \"NAME=VALUE\" strings that override
`process-environment'; DIRECTORY is the working directory.  CODING decodes
both streams.  NAME labels the process, by default after the program."
  (unless (and (consp command) (cl-every #'stringp command))
    (signal 'wrong-type-argument (list 'list-of-strings command)))
  (unless (memq output '(string json))
    (signal 'wrong-type-argument (list '(member string json) output)))
  (unless (or (null timeout) (and (numberp timeout) (> timeout 0)))
    (signal 'wrong-type-argument (list '(or null (number > 0)) timeout)))
  (let* ((eff-node (or node egaf-current-target-node))
         (remote-p (and (stringp eff-node)
                        (not (string-empty-p eff-node))
                        (not (equal eff-node "local"))
                        (functionp egaf-remote-process-runner)))
         (name (or name (file-name-nondirectory (car command))))
         (job (egaf-process--job-create
               :name name :callback callback :output output
               :stdout (unless remote-p
                         (generate-new-buffer (format " *%s stdout*" name) t))
               :stderr (unless remote-p
                         (generate-new-buffer (format " *%s stderr*" name) t)))))
    (if remote-p
        (condition-case error
            (progn
              (when timeout
                (setf (egaf-process--job-timer job)
                      (run-at-time timeout nil #'egaf-process--expire job timeout)))
              (let ((cancel
                     (funcall egaf-remote-process-runner
                              eff-node command
                              :environment environment
                              :directory directory
                              :timeout timeout
                              :name name
                              :settle (lambda (status exit stdout-str stderr-str &optional msg)
                                        (egaf-process--deliver
                                         job (list :status status
                                                   :exit exit
                                                   :output (if (eq status 'exit)
                                                               (egaf-process--decode
                                                                (or stdout-str "") output)
                                                             stdout-str)
                                                   :stderr (or stderr-str "")
                                                   :message msg))))))
                (when (functionp cancel)
                  (setf (egaf-process--job-cancel-fn job) cancel))))
          (error
           (let ((message (error-message-string error)))
             (setf (egaf-process--job-timer job)
                   (run-at-time 0 nil #'egaf-process--deliver job
                                (list :status 'failed :message message))))))
      (condition-case error
          (let ((default-directory (if directory
                                       (file-name-as-directory (expand-file-name directory))
                                     default-directory))
                (process-environment (append environment process-environment)))
            (setf (egaf-process--job-process job)
                  (make-process
                   :name name
                   :buffer (egaf-process--job-stdout job)
                   :stderr (egaf-process--job-stderr job)
                   :command command
                   :connection-type 'pipe
                   :noquery t
                   :coding coding
                   :sentinel (lambda (process _event)
                               (when (memq (process-status process) '(exit signal failed))
                                 (egaf-process--settle job process)))))
            (when-let* ((pipe (get-buffer-process (egaf-process--job-stderr job))))
              (set-process-sentinel pipe #'ignore))
            (when timeout
              (setf (egaf-process--job-timer job)
                    (run-at-time timeout nil #'egaf-process--expire job timeout))))
        (error
         (egaf-process--kill-streams job)
         (let ((message (error-message-string error)))
           (setf (egaf-process--job-timer job)
                 (run-at-time 0 nil #'egaf-process--deliver job
                              (list :status 'failed :message message)))))))
    job))

(defun egaf-process-cancel (job)
  "Stop JOB without running its callback.
Return non-nil when JOB had not settled yet."
  (unless (egaf-process--job-settled job)
    (setf (egaf-process--job-settled job) t)
    (when-let* ((timer (egaf-process--job-timer job)))
      (cancel-timer timer))
    (when-let* ((deferred (egaf-process--job-deferred job)))
      (cancel-timer deferred)
      (setf (egaf-process--job-deferred job) nil))
    (when-let* ((cancel-fn (egaf-process--job-cancel-fn job)))
      (setf (egaf-process--job-cancel-fn job) nil)
      (ignore-errors (funcall cancel-fn)))
    (let ((process (egaf-process--job-process job)))
      (if (process-live-p process)
          (delete-process process)
        (egaf-process--kill-streams job)))
    t))

(defun egaf-process-live-p (job)
  "Return non-nil while JOB has neither settled nor been cancelled."
  (and (egaf-process--job-p job)
       (not (egaf-process--job-settled job))))




(define-error 'egaf-resource-error "Invalid EGAF Resource operation"
  'egaf-reactive-error)

(cl-defstruct (egaf-resource
               (:constructor egaf--resource-create))
  "A Scope-owned resource with one current loader request."
  loader
  state
  scope
  cleanup
  name
  request
  timeout
  keep-value
  has-value-p
  (active-p t))

(cl-defstruct (egaf-resource-result
               (:constructor egaf--resource-result-create))
  "A Resource loader result with VALUE and optional CLEANUP."
  value
  cleanup)

(defun egaf--resource-state (status value error)
  "Return a Resource state plist for STATUS, VALUE, and ERROR."
  (list :status status :value value :error error))

(defun egaf--resource-parent-scope (scope)
  "Return explicit SCOPE or the current active Scope."
  (or scope (egaf-current-effect-scope)))

(defun egaf--resource-child-scope (scope name)
  "Create a Resource Scope named NAME under SCOPE when present, otherwise detached."
  (if scope
      (egaf-scope-run scope
       (lambda () (egaf-effect-scope :name name)))
    (egaf-effect-scope :detached t :name name)))

(defun egaf--resource-require-active (resource)
  "Return active RESOURCE or signal a Resource error."
  (unless (and (egaf-resource-p resource)
               (egaf-resource-active-p resource))
    (signal 'egaf-resource-error
            (list "EGAF Resource is not active")))
  resource)

(defun egaf--resource-set-state (resource status value error)
  "Set RESOURCE state to STATUS, VALUE, and ERROR."
  (setf (egaf-value (egaf-resource-state resource))
        (egaf--resource-state status value error)))

(defun egaf--resource-run-cleanup (resource)
  "Run RESOURCE's current cleanup once."
  (when-let* ((cleanup (egaf-resource-cleanup resource)))
    (setf (egaf-resource-cleanup resource) nil)
    (funcall cleanup)))

(defun egaf--resource-normalize-result (result)
  "Return (VALUE CLEANUP) from loader RESULT."
  (if (egaf-resource-result-p result)
      (list (egaf-resource-result-value result)
            (egaf-resource-result-cleanup result))
    (list result nil)))

(cl-defun egaf-resource-result (value &key cleanup)
  "Return a Resource loader result containing VALUE and optional CLEANUP.

CLEANUP must be nil or a zero-argument function.  The Resource runs it when
clearing or replacing the value and on disposal.  A first completion arriving
after cancellation is discarded and cleaned up; duplicate completions are
ignored.  A loader must transfer each result to only one Resource."
  (when (and cleanup (not (functionp cleanup)))
    (signal 'wrong-type-argument (list 'functionp cleanup)))
  (egaf--resource-result-create :value value :cleanup cleanup))

(cl-defun egaf-resource (loader &key (immediate t) scope name timeout keep-value)
  "Create a Scope-owned Resource backed by LOADER.
LOADER returns a value, `egaf-resource-result', or an `egaf-async'
operation.
IMMEDIATE starts loading before returning; otherwise status starts as `idle'.
TIMEOUT is nil or positive seconds, applied to asynchronous waiting only.
With KEEP-VALUE non-nil, reload reports `refreshing' and retains the last
successful value until a replacement succeeds.  Failure or cancellation also
retains it.  Otherwise reload clears and cleans up the old value immediately.
The Resource owns a child Scope under SCOPE or the current Scope; without a
parent it is detached and the caller must dispose it."
  (egaf--assert-not-rendering 'create-resource)
  (unless (functionp loader)
    (signal 'wrong-type-argument (list 'functionp loader)))
  (egaf--load-check-timeout timeout)
  (let* ((parent (egaf--resource-parent-scope scope))
         (owned-scope (egaf--resource-child-scope parent name))
         resource)
    (setq resource
          (egaf--resource-create
           :loader loader :timeout timeout :keep-value keep-value
           :state (egaf-ref (egaf--resource-state 'idle nil nil) :name name)
           :scope owned-scope :name name))
    (egaf-scope-run
     owned-scope
     (lambda ()
       (egaf-on-scope-dispose
        (lambda ()
          (setf (egaf-resource-active-p resource) nil)
          (unwind-protect
              (egaf--load-abort (egaf-resource-request resource))
            (setf (egaf-resource-request resource) nil)
            (egaf--resource-run-cleanup resource))))))
    (condition-case err
        (progn (when immediate (egaf-resource-load resource)) resource)
      ((error quit)
       (egaf-resource-dispose resource)
       (signal (car err) (cdr err))))))

(defun egaf-resource-status (resource)
  "Return RESOURCE status: idle, loading, refreshing, success, error or cancelled."
  (plist-get (egaf-value (egaf-resource-state resource)) :status))

(defun egaf-resource-value (resource)
  "Return RESOURCE's successful value, or nil before success."
  (plist-get (egaf-value (egaf-resource-state resource)) :value))

(defun egaf-resource-error (resource)
  "Return RESOURCE's current loader failure or cancellation condition, or nil."
  (plist-get (egaf-value (egaf-resource-state resource)) :error))

(defun egaf--resource-discard-result (result)
  "Release RESULT's cleanup after its request became obsolete."
  (when (and (egaf-resource-result-p result)
             (egaf-resource-result-cleanup result))
    (funcall (egaf-resource-result-cleanup result))))

(defun egaf--resource-accept (resource task result)
  "Install RESULT only while TASK remains RESOURCE's current request."
  (pcase-let ((`(,value ,cleanup) (egaf--resource-normalize-result result)))
    (condition-case err
        (egaf--resource-run-cleanup resource)
      ((error quit)
       (egaf--resource-discard-result result)
       (when (and (egaf-resource-active-p resource)
                  (eq task (egaf-resource-request resource)))
         (setf (egaf-resource-has-value-p resource) nil)
         (egaf--resource-set-state resource 'error nil err))
       (signal (car err) (cdr err))))
    ;; Cleanup is user code: it can dispose the owner or start a newer load.
    (if (and (egaf-resource-active-p resource)
             (eq task (egaf-resource-request resource)))
        (progn
          (setf (egaf-resource-cleanup resource) cleanup
                (egaf-resource-has-value-p resource) t)
          (egaf--resource-set-state resource 'success value nil))
      (egaf--resource-discard-result result))))

(defun egaf--resource-reject (resource condition)
  "Record RESOURCE's current loader failure or cancellation CONDITION."
  (egaf--resource-set-state
   resource (if (memq (car condition) '(egaf-async-cancelled quit)) 'cancelled 'error)
   (when (egaf-resource-has-value-p resource) (egaf-resource-value resource)) condition)
  (when (eq (car condition) 'quit) (signal 'quit (cdr condition))))

(defun egaf-resource-load (resource)
  "Reload RESOURCE and return it, without waiting for asynchronous completion.
Cancel the previous request before starting the next.  Only the current
request can publish a result.  Loader failures become observable state;
cleanup and rendering failures still signal normally.  Reload after error,
timeout or cancellation retries the loader; no automatic retry is performed."
  (egaf--assert-not-rendering 'load-resource)
  (egaf--resource-require-active resource)
  (let ((previous (egaf-resource-request resource)) task)
    (setq task
          (egaf--load-task-create
           :scope (egaf-resource-scope resource)
           :timeout (egaf-resource-timeout resource)
           :success (lambda (result) (egaf--resource-accept resource task result))
           :failure (lambda (condition)
                      (when (and (egaf-resource-active-p resource)
                                 (eq task (egaf-resource-request resource)))
                        (egaf--resource-reject resource condition)))
           :discard #'egaf--resource-discard-result))
    ;; Reserve ownership before invoking cancellation/cleanup or publishing
    ;; loading. Any of those callbacks can synchronously replace this request.
    (setf (egaf-resource-request resource) task)
    (condition-case err
        (progn
          (egaf--load-abort previous)
          (when (egaf--load-task-pending-p task)
            (unless (egaf-resource-keep-value resource)
              (setf (egaf-resource-has-value-p resource) nil)
              (egaf--resource-run-cleanup resource))
            (when (egaf--load-task-pending-p task)
              (egaf--resource-set-state
               resource (if (egaf-resource-has-value-p resource) 'refreshing 'loading)
               (when (egaf-resource-has-value-p resource) (egaf-resource-value resource)) nil)
              (egaf--load-start
               task (lambda ()
                      (funcall (egaf-resource-loader resource)))))))
      ((error quit)
       (egaf--load-abort task)
       (signal (car err) (cdr err)))))
  resource)

(defun egaf-resource-cancel (resource)
  "Cancel RESOURCE's pending load without disposing it, and return RESOURCE.
The first late completion is discarded, even when external work cannot be
cancelled.  The Resource may be loaded again.  No pending request is a no-op."
  (egaf--assert-not-rendering 'cancel-resource)
  (egaf--resource-require-active resource)
  (egaf--load-abort (egaf-resource-request resource) '(egaf-async-cancelled))
  resource)

(defun egaf-resource-dispose (resource)
  "Dispose RESOURCE and return cleanup errors collected by its Scope."
  (egaf--assert-not-rendering 'dispose-resource)
  (unless (egaf-resource-p resource)
    (signal 'wrong-type-argument (list 'egaf-resource-p resource)))
  (when (egaf-resource-active-p resource)
    (setf (egaf-resource-active-p resource) nil)
    (egaf-scope-stop (egaf-resource-scope resource))))

(cl-defun egaf-error-boundary-run (function handler &key name)
  "Run FUNCTION and handle its signaled error with HANDLER.

HANDLER receives the raw condition object and its return value becomes the
boundary result.  NAME is accepted for caller diagnostics and does not change
control flow.  Errors signaled outside FUNCTION, or by HANDLER itself, are not
swallowed by this boundary."
  (ignore name)
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (unless (functionp handler)
    (signal 'wrong-type-argument (list 'functionp handler)))
  (condition-case err
      (funcall function)
    (error
     (funcall handler err))))



;;;; Async Remote Image URL Resolver & Disk Cache (for `egaf-image')

(defcustom egaf-image-cache-dir
  (expand-file-name "emacs-gfx/egaf-images"
                    (or (getenv "XDG_CACHE_HOME") "~/.cache"))
  "Directory caching remote HTTP(S) images loaded by `egaf-image'."
  :type 'directory
  :group 'egaf)

(defvar egaf--image-resolved (make-hash-table :test #'equal)
  "Map from remote URL to verified local cache file path.")

(defvar egaf--image-failed (make-hash-table :test #'equal)
  "Map from failed remote URL to monotonic retry-after timestamp.")

(defvar egaf--image-waiters (make-hash-table :test #'equal)
  "Map from in-flight remote URL to list of `(lambda (local-file))' callbacks.")

(defvar egaf--image-queue nil
  "FIFO list of remote URLs waiting for a free download slot.")

(defvar egaf--image-in-flight 0
  "Number of active concurrent remote image downloads.")

(defconst egaf--image-max-concurrent 6
  "Maximum concurrent background image fetches.")

(defun egaf--image-cache-path (url)
  "Compute deterministic cache file path under `egaf-image-cache-dir' for URL."
  (let* ((clean (if (string-match "\\`\\([^?#]+\\)" url) (match-string 1 url) url))
         (raw-ext (downcase (or (file-name-extension clean) "jpg")))
         (ext (if (member raw-ext '("jpg" "jpeg" "png" "webp" "gif")) raw-ext "jpg")))
    (expand-file-name (format "%s.%s" (secure-hash 'sha256 url) ext)
                      egaf-image-cache-dir)))

(defun egaf--image-notify-waiters (url path)
  "Deliver resolved local PATH (or nil) to all registered waiters for URL."
  (let ((cbs (nreverse (gethash url egaf--image-waiters))))
    (remhash url egaf--image-waiters)
    (dolist (cb cbs)
      (when (functionp cb)
        (ignore-errors (funcall cb path))))))

(defun egaf--image-pump-queue ()
  "Launch queued remote image fetches up to `egaf--image-max-concurrent'."
  (while (and egaf--image-queue
              (< egaf--image-in-flight egaf--image-max-concurrent))
    (let* ((url (pop egaf--image-queue))
           (dest (egaf--image-cache-path url))
           (tmp (format "%s.part.%d" dest (random 1000000))))
      (make-directory egaf-image-cache-dir t)
      (cl-incf egaf--image-in-flight)
      (let ((cur-url url)
            (cur-dest dest)
            (cur-tmp tmp))
        (egaf-process-run
         (list "curl" "-fsSL" "--max-time" "15" "--noproxy" "*" "-o" cur-tmp cur-url)
         :timeout 18.0
         :name "egaf-img-fetch"
         :callback
         (lambda (res)
           (setq egaf--image-in-flight (max 0 (1- egaf--image-in-flight)))
           (let ((ok (and (eq (plist-get res :status) 'exit)
                          (eql (plist-get res :exit) 0)
                          (file-readable-p cur-tmp)
                          (> (or (file-attribute-size (file-attributes cur-tmp)) 0) 64))))
             (if ok
                 (progn
                   (ignore-errors (rename-file cur-tmp cur-dest t))
                   (puthash cur-url cur-dest egaf--image-resolved)
                   (remhash cur-url egaf--image-failed)
                   (egaf--image-notify-waiters cur-url cur-dest))
               (ignore-errors (delete-file cur-tmp))
               (puthash cur-url (+ (float-time) 30.0) egaf--image-failed)
               (egaf--image-notify-waiters cur-url nil)))
           (egaf--image-pump-queue)))))))

(defun egaf-image-resolve-url (url &optional on-ready)
  "Resolve remote HTTP(S) image URL to a cached local file path, or nil.
When not yet cached locally, starts a non-blocking background fetch (skipped
in batch/noninteractive mode) and invokes ON-READY `(lambda (local-path))'
when the image becomes readable on disk."
  (when (and (stringp url)
             (or (string-prefix-p "http://" url)
                 (string-prefix-p "https://" url)))
    (let ((hit (gethash url egaf--image-resolved)))
      (cond
       ((and hit (file-readable-p hit))
        hit)
       (t
        (when hit (remhash url egaf--image-resolved))
        (let ((dest (egaf--image-cache-path url)))
          (if (and (file-readable-p dest)
                   (> (or (file-attribute-size (file-attributes dest)) 0) 64))
              (puthash url dest egaf--image-resolved)
            (unless (or noninteractive
                        (and (boundp 'egfx-default-backend)
                             (eq egfx-default-backend 'mock))
                        (let ((until (gethash url egaf--image-failed)))
                          (and until (< (float-time) until))))
              (let ((existing (gethash url egaf--image-waiters 'none)))
                (if (not (eq existing 'none))
                    (when (and (functionp on-ready) (not (memq on-ready existing)))
                      (puthash url (cons on-ready existing) egaf--image-waiters))
                  (puthash url (if (functionp on-ready) (list on-ready) nil)
                           egaf--image-waiters)
                  (setq egaf--image-queue (nconc egaf--image-queue (list url)))
                  (egaf--image-pump-queue))))
            nil)))))))

(defun egaf-image-cache-clear ()
  "Clear in-memory remote image cache tables."
  (interactive)
  (clrhash egaf--image-resolved)
  (clrhash egaf--image-failed)
  t)

(provide 'egaf-async)
;;; egaf-async.el ends here
