;;; egaf-async.el --- Non-blocking subprocesses, async loaders & scoped resources -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Asynchronous execution, run-to-completion subprocesses (with JSON output,
;; stderr capture, timeout, and cancellation), and Scope-owned reactive
;; Resources for EGAF applications.

;;; Code:

(require 'cl-lib)
(require 'json)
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
  name process timer deferred stdout stderr callback output settled cancel-fn
  remote-session)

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
        (let ((egaf--active-remote-session
               (or (egaf-process--job-remote-session job)
                   egaf--active-remote-session)))
          (funcall callback result))))))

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
               :remote-session egaf--active-remote-session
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

(defvar egaf--image-queued-set (make-hash-table :test #'equal)
  "Set of URLs currently waiting in `egaf--image-queue' for O(1) dedup.")

(defvar egaf--image-pump-timer nil
  "Coalesced background timer draining `egaf--image-queue' off the frame path.")

(defvar egaf--image-in-flight 0
  "Number of active concurrent remote image downloads.")

(defconst egaf--image-max-concurrent 6
  "Maximum concurrent background image fetches.")

(defconst egaf--image-spawns-per-tick 2
  "Maximum `curl' subprocesses forked per timer slice to avoid main-thread spikes.")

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

(defun egaf--image-schedule-pump ()
  "Schedule `egaf--image-pump-queue' off the critical GPU scene commit path."
  (when (and egaf--image-queue
             (< egaf--image-in-flight egaf--image-max-concurrent)
             (not (timerp egaf--image-pump-timer)))
    (setq egaf--image-pump-timer
          (run-at-time 0.012 nil
                       (lambda ()
                         (setq egaf--image-pump-timer nil)
                         (egaf--image-pump-queue))))))

(defun egaf--image-pump-queue ()
  "Launch up to `egaf--image-spawns-per-tick' queued image fetches off-frame."
  (let ((spawned 0)
        (dir-ensured nil))
    (while (and egaf--image-queue
                (< egaf--image-in-flight egaf--image-max-concurrent)
                (< spawned egaf--image-spawns-per-tick))
      (let* ((url (pop egaf--image-queue))
             (_ (remhash url egaf--image-queued-set))
             (dest (egaf--image-cached-dest url))
             (tmp (format "%s.part.%d" dest (random 1000000))))
        (unless dir-ensured
          (make-directory egaf-image-cache-dir t)
          (setq dir-ensured t))
        (setq spawned (1+ spawned))
        (cl-incf egaf--image-in-flight)
        (let* ((cur-url url)
               (cur-dest dest)
               (cur-tmp tmp)
               (win-p (eq system-type 'windows-nt))
               (ascii-stage
                (if (and win-p (string-match-p "[^\000-\177]" cur-tmp))
                    (expand-file-name
                     (format "egaf-img-%d-%d.part" (emacs-pid) (random 1000000))
                     (or (getenv "TEMP") "C:/Windows/Temp"))
                  cur-tmp))
               (curl-cmd
                (append (list "curl" "-fsSL" "--max-time" "15")
                        (when win-p (list "--ssl-no-revoke"))
                        (list "-o" ascii-stage cur-url))))
          (egaf-process-run
           curl-cmd
           :timeout 18.0
           :name "egaf-img-fetch"
           :callback
           (lambda (res)
             (setq egaf--image-in-flight (max 0 (1- egaf--image-in-flight)))
             (let ((ok (and (eq (plist-get res :status) 'exit)
                            (eql (plist-get res :exit) 0)
                            (file-readable-p ascii-stage)
                            (> (or (file-attribute-size (file-attributes ascii-stage)) 0) 64))))
               (if ok
                   (progn
                     (ignore-errors
                       (copy-file ascii-stage cur-dest t)
                       (delete-file ascii-stage))
                     (puthash cur-url cur-dest egaf--image-resolved)
                     (remhash cur-url egaf--image-failed)
                     (egaf--image-notify-waiters cur-url cur-dest))
                 (ignore-errors (delete-file ascii-stage))
                 (unless (equal ascii-stage cur-tmp)
                   (ignore-errors (delete-file cur-tmp)))
                 (puthash cur-url (+ (float-time) 30.0) egaf--image-failed)
                 (egaf--image-notify-waiters cur-url nil)))
             (egaf--image-schedule-pump))))))
    (when (and egaf--image-queue
               (< egaf--image-in-flight egaf--image-max-concurrent))
      (egaf--image-schedule-pump))))

(defvar egaf--bench-sink)

(defvar egaf--image-path-cache (make-hash-table :test #'equal :size 256)
  "Bounded cache mapping remote image URL strings to local disk cache paths.")

(defvar egaf--image-miss-until (make-hash-table :test #'equal :size 256)
  "Short-TTL negative disk-probe cache for unfetched mock/offline URLs.")

(defun egaf--image-cached-dest (url)
  "Return deterministic disk cache path for URL without repeated SHA-256."
  (or (gethash url egaf--image-path-cache)
      (progn
        (when (> (hash-table-count egaf--image-path-cache) 4096)
          (clrhash egaf--image-path-cache))
        (puthash url (egaf--image-cache-path url) egaf--image-path-cache))))

(defun egaf-image-resolve-url (url &optional on-ready)
  "Resolve remote HTTP(S) image URL to a cached local file path, or nil.
When not yet cached locally, starts a non-blocking background fetch (skipped
in batch/noninteractive mode) and invokes ON-READY `(lambda (local-path))'
when the image becomes readable on disk."
  (when egaf--bench-sink
    (aset egaf--bench-sink 16 (1+ (aref egaf--bench-sink 16))))
  (when (and (stringp url)
             (or (string-prefix-p "http://" url)
                 (string-prefix-p "https://" url)))
    (or (gethash url egaf--image-resolved)
        (let ((existing (gethash url egaf--image-waiters 'none)))
          (cond
           ;; 1. Already downloading in background: attach waiter in O(1), zero disk/crypto!
           ((not (eq existing 'none))
            (when (and (functionp on-ready) (not (memq on-ready existing)))
              (puthash url (cons on-ready existing) egaf--image-waiters))
            nil)
           ;; 2. Recent download failure backoff: skip disk/crypto!
           ((let ((until (gethash url egaf--image-failed)))
              (and until (< (float-time) until)))
            nil)
           ;; 3. Short negative probe TTL in mock/noninteractive mode: skip repeated `stat'!
           ((let ((m-until (gethash url egaf--image-miss-until)))
              (and m-until (< (float-time) m-until)))
            nil)
           (t
            (let ((dest (egaf--image-cached-dest url)))
              (if (and (file-readable-p dest)
                       (> (or (file-attribute-size (file-attributes dest)) 0) 64))
                  (progn
                    (remhash url egaf--image-miss-until)
                    (puthash url dest egaf--image-resolved))
                (if (or noninteractive
                        (and (boundp 'egfx-default-backend)
                             (eq egfx-default-backend 'mock))
                        ;; RFC 2606 `.invalid' fixture URLs never resolve over HTTP
                        (string-match-p "\\`https?://[^/]*\\.invalid\\(?:/\\|:\\|\\'\\)" url))
                    (progn
                      (when (> (hash-table-count egaf--image-miss-until) 4096)
                        (clrhash egaf--image-miss-until))
                      (puthash url (+ (float-time) 60.0) egaf--image-miss-until))
                  (puthash url (if (functionp on-ready) (list on-ready) nil)
                           egaf--image-waiters)
                  (unless (gethash url egaf--image-queued-set)
                    (puthash url t egaf--image-queued-set)
                    (setq egaf--image-queue (nconc egaf--image-queue (list url))))
                  (egaf--image-schedule-pump))
                nil))))))))

(defun egaf-image-cache-clear ()
  "Clear in-memory remote image cache tables."
  (interactive)
  (clrhash egaf--image-resolved)
  (clrhash egaf--image-failed)
  (clrhash egaf--image-path-cache)
  (clrhash egaf--image-miss-until)
  t)

;;;; Opaque Pagination Cursor Codec & Keep-Alive NDJSON Worker RPC Pool

(defconst egaf--cursor-prefix "__egaf_cursor__:"
  "Prefix marking type-preserving serialized pagination cursor tokens.")

(defun egaf--plist-to-json-hash (val)
  "Convert Elisp plists/lists in VAL into `json-serialize'-friendly objects."
  (cond
   ((or (null val) (eq val :false) (numberp val) (stringp val) (hash-table-p val))
    val)
   ((eq val t) t)
   ((symbolp val) (symbol-name val))
   ((vectorp val)
    (vconcat (mapcar #'egaf--plist-to-json-hash val)))
   ((and (consp val) (keywordp (car val)))
    (let ((ht (make-hash-table :test #'equal))
          (p val))
      (while p
        (let ((k (car p))
              (v (cadr p)))
          (when (keywordp k)
            (puthash (substring (symbol-name k) 1)
                     (if (null v) :null (egaf--plist-to-json-hash v))
                     ht)))
        (setq p (cddr p)))
      ht))
   ((consp val)
    (vconcat (mapcar #'egaf--plist-to-json-hash val)))
   (t val)))

(defun egaf-encode-cursor (value)
  "Encode heterogeneous pagination cursor VALUE as an opaque string token.
Preserves integer, string, array, and object cursors (`{\"skip\": 15}') losslessly
across Elisp state and NDJSON boundaries.  Returns nil for nil or empty string."
  (cond
   ((or (null value) (equal value "")) nil)
   ((and (stringp value) (string-prefix-p egaf--cursor-prefix value)) value)
   (t (concat egaf--cursor-prefix
              (json-serialize (egaf--plist-to-json-hash value)
                              :null-object :null
                              :false-object :false)))))

(defun egaf-decode-cursor (token)
  "Decode an opaque pagination cursor TOKEN produced by `egaf-encode-cursor'."
  (cond
   ((or (null token) (equal token "")) nil)
   ((and (stringp token) (string-prefix-p egaf--cursor-prefix token))
    (let ((raw (substring token (length egaf--cursor-prefix))))
      (condition-case nil
          (json-parse-string raw
                             :object-type 'plist
                             :array-type 'list
                             :null-object nil
                             :false-object :false)
        (error raw))))
   (t token)))

(cl-defstruct (egaf-worker (:constructor egaf--worker-make) (:copier nil))
  "Managed keep-alive NDJSON worker RPC client with TTL cache and mock mode."
  name
  command
  environment
  directory
  (default-timeout 25.0)
  mock-handler
  on-event
  process
  buffer
  stderr-buffer
  (seq 0)
  (pending (make-hash-table :test #'eql))
  (cache (make-hash-table :test #'equal)))

(defun egaf--worker-deliver (callback payload &optional remote-session)
  "Invoke worker RPC CALLBACK with PAYLOAD safely outside render/observer pass."
  (when (functionp callback)
    (let ((sess (or remote-session egaf--active-remote-session)))
      (if (or (bound-and-true-p egaf--render-phase-p)
              (bound-and-true-p egaf--observer))
          (run-at-time 0 nil
                       (lambda ()
                         (let ((egaf--active-remote-session sess))
                           (funcall callback payload))))
        (let ((egaf--active-remote-session sess))
          (funcall callback payload))))))

(defun egaf--worker-fail-all (worker reason)
  "Reject all pending RPC requests on WORKER with error string REASON."
  (let ((entries nil)
        (tbl (egaf-worker-pending worker)))
    (maphash (lambda (_id rec) (push rec entries)) tbl)
    (clrhash tbl)
    (dolist (rec (nreverse entries))
      (when-let* ((tm (plist-get rec :timer)))
        (when (timerp tm) (ignore-errors (cancel-timer tm))))
      (egaf--worker-deliver (plist-get rec :callback)
                            (list :ok nil :error reason)))))

(defun egaf--worker-handle-line (worker line)
  "Parse and dispatch one complete NDJSON response or event LINE for WORKER."
  (let ((trimmed (string-trim line)))
    (unless (string-empty-p trimmed)
      (let ((msg (condition-case nil
                     (json-parse-string trimmed
                                        :object-type 'plist
                                        :array-type 'list
                                        :null-object nil
                                        :false-object :false)
                   (error nil))))
        (when (consp msg)
          (let ((id (plist-get msg :id))
                (ev (plist-get msg :event)))
            (cond
             ((integerp id)
              (when-let* ((rec (gethash id (egaf-worker-pending worker))))
                (remhash id (egaf-worker-pending worker))
                (when-let* ((tm (plist-get rec :timer)))
                  (when (timerp tm) (ignore-errors (cancel-timer tm))))
                (let* ((ok (not (memq (plist-get msg :ok) '(nil :false))))
                       (data (plist-get msg :data))
                       (err (plist-get msg :error))
                       (ck (plist-get rec :cache-key))
                       (ttl (plist-get rec :ttl)))
                  (when (and ok ck (numberp ttl) (> ttl 0))
                    (puthash ck (cons (+ (float-time) (float ttl)) data)
                             (egaf-worker-cache worker)))
                  (egaf--worker-deliver
                   (plist-get rec :callback)
                   (if ok
                       (list :ok t :data data)
                     (list :ok nil :error (or err "Worker request failed")))
                   (plist-get rec :remote-session)))))
             ((and ev (functionp (egaf-worker-on-event worker)))
              (egaf--worker-deliver (egaf-worker-on-event worker) msg)))))))))

(defun egaf--worker-filter (worker proc chunk)
  "Accumulate stdout CHUNK from PROC and drain complete NDJSON lines."
  (let ((buf (egaf-worker-buffer worker)))
    (when (buffer-live-p buf)
      (let (lines)
        (with-current-buffer buf
          (goto-char (point-max))
          (insert chunk)
          (goto-char (point-min))
          (while (search-forward "\n" nil t)
            (push (buffer-substring-no-properties (point-min) (1- (point))) lines)
            (delete-region (point-min) (point))))
        (dolist (ln (nreverse lines))
          (ignore-errors (egaf--worker-handle-line worker ln))))
      (ignore proc))))

(defun egaf--worker-ensure-process (worker)
  "Ensure WORKER has a live NDJSON subprocess, spawning or restarting it."
  (let ((proc (egaf-worker-process worker)))
    (if (process-live-p proc)
        proc
      (let* ((raw-cmd (egaf-worker-command worker))
             (cmd (if (functionp raw-cmd) (funcall raw-cmd) raw-cmd)))
        (unless (and (consp cmd) (cl-every #'stringp cmd))
          (error "egaf-worker `%s' command unavailable: %S"
                 (egaf-worker-name worker) cmd))
        (dolist (b (list (egaf-worker-buffer worker)
                         (egaf-worker-stderr-buffer worker)))
          (when (buffer-live-p b)
            (let ((kill-buffer-query-functions nil)) (kill-buffer b))))
        (let* ((nm (format "%s" (or (egaf-worker-name worker) "egaf-worker")))
               (out-buf (generate-new-buffer (format " *%s*" nm) t))
               (err-buf (generate-new-buffer (format " *%s stderr*" nm) t))
               (raw-dir (egaf-worker-directory worker))
               (dir (if (functionp raw-dir) (funcall raw-dir) raw-dir))
               (raw-env (egaf-worker-environment worker))
               (env (if (functionp raw-env) (funcall raw-env) raw-env))
               (db-mod (and (fboundp 'egaf-db-node-module)
                            (ignore-errors (egaf-db-node-module))))
               (default-directory (if dir
                                      (file-name-as-directory (expand-file-name dir))
                                    default-directory))
               (process-environment
                (append env
                        (when (and (stringp db-mod) (file-exists-p db-mod))
                          (list (concat "EGAF_DB_MODULE=" db-mod)))
                        process-environment))
               (fresh
                (make-process
                 :name nm
                 :buffer out-buf
                 :stderr err-buf
                 :command cmd
                 :connection-type 'pipe
                 :noquery t
                 :coding 'utf-8-unix
                 :filter (lambda (p chunk) (egaf--worker-filter worker p chunk))
                 :sentinel (lambda (p _ev)
                             (when (and (eq p (egaf-worker-process worker))
                                        (memq (process-status p) '(exit signal failed)))
                               (let ((err-txt
                                      (string-trim
                                       (if (buffer-live-p err-buf)
                                           (with-current-buffer err-buf
                                             (buffer-substring-no-properties
                                              (max (point-min) (- (point-max) 512))
                                              (point-max)))
                                         ""))))
                                 (setf (egaf-worker-process worker) nil)
                                 (egaf--worker-fail-all
                                  worker
                                  (if (string-empty-p err-txt)
                                      (format "%s exited (%s)" nm (process-exit-status p))
                                    err-txt))))))))
          (when-let* ((ep (get-buffer-process err-buf)))
            (set-process-sentinel ep #'ignore))
          (setf (egaf-worker-buffer worker) out-buf
                (egaf-worker-stderr-buffer worker) err-buf
                (egaf-worker-process worker) fresh)
          fresh)))))

(cl-defun egaf-worker-create (&key (name "egaf-worker") command environment
                                   directory (timeout 25.0) mock-handler on-event)
  "Create a managed keep-alive NDJSON worker RPC client.
COMMAND is a list of strings (or zero-arg function returning one) spawned on
demand over a pipe.  Each request sends `{id, op, params}\\n' and resolves
against `{id, ok, data, error}\\n'; unsolicited `{event, ...}\\n' lines invoke
ON-EVENT.  When MOCK-HANDLER `(lambda (op params) -> data)' is provided,
batch/noninteractive and `'mock'-backend runs resolve deterministically in
memory with zero subprocess or network I/O."
  (egaf--worker-make
   :name name
   :command command
   :environment environment
   :directory directory
   :default-timeout timeout
   :mock-handler mock-handler
   :on-event on-event))

(cl-defun egaf-worker-call (worker op &optional params callback
                                   &key cache-key ttl force timeout)
  "Send RPC request OP with PARAMS plist to keep-alive NDJSON WORKER.
Invokes CALLBACK with `(:ok t :data DATA)' or `(:ok nil :error MSG)'.
When CACHE-KEY and positive TTL (seconds) are given and FORCE is nil, serves
unexpired cached responses immediately.  Returns a zero-arg cancel function."
  (unless (egaf-worker-p worker)
    (signal 'wrong-type-argument (list 'egaf-worker-p worker)))
  (let* ((op-str (cond ((keywordp op) (substring (symbol-name op) 1))
                       ((symbolp op) (symbol-name op))
                       (t (format "%s" op))))
         (hit (and cache-key (not force)
                   (gethash cache-key (egaf-worker-cache worker)))))
    (cond
     ((and hit (> (car hit) (float-time)))
      (egaf--worker-deliver callback (list :ok t :data (cdr hit) :cached t))
      #'ignore)
     ((and (functionp (egaf-worker-mock-handler worker))
           (or noninteractive
               (and (boundp 'egfx-default-backend)
                    (eq egfx-default-backend 'mock))))
      (condition-case err
          (let ((data (funcall (egaf-worker-mock-handler worker) op-str params)))
            (when (and cache-key (numberp ttl) (> ttl 0))
              (puthash cache-key (cons (+ (float-time) (float ttl)) data)
                       (egaf-worker-cache worker)))
            (egaf--worker-deliver callback (list :ok t :data data :mock t)))
        (error
         (egaf--worker-deliver callback
                               (list :ok nil :error (error-message-string err)))))
      #'ignore)
     (t
      (condition-case err
          (let* ((proc (egaf--worker-ensure-process worker))
                 (req-id (cl-incf (egaf-worker-seq worker)))
                 (tsec (or timeout (egaf-worker-default-timeout worker)))
                 (payload (make-hash-table :test #'equal))
                 (tm (when (and (numberp tsec) (> tsec 0))
                       (run-at-time
                        tsec nil
                        (lambda ()
                          (when-let* ((rec (gethash req-id (egaf-worker-pending worker))))
                            (remhash req-id (egaf-worker-pending worker))
                            (egaf--worker-deliver
                             (plist-get rec :callback)
                             (list :ok nil
                                   :error (format "%s `%s' timed out after %ss"
                                                  (egaf-worker-name worker)
                                                  op-str tsec))
                             (plist-get rec :remote-session))))))))
            (puthash "id" req-id payload)
            (puthash "op" op-str payload)
            (puthash "params"
                     (if params
                         (egaf--plist-to-json-hash params)
                       (make-hash-table :test #'equal))
                     payload)
            (puthash req-id
                     (list :callback callback
                           :cache-key cache-key
                           :ttl ttl
                           :timer tm
                           :remote-session egaf--active-remote-session)
                     (egaf-worker-pending worker))
            (process-send-string
             proc
             (concat (json-serialize payload
                                     :null-object :null
                                     :false-object :false)
                     "\n"))
            (lambda ()
              (when-let* ((rec (gethash req-id (egaf-worker-pending worker))))
                (remhash req-id (egaf-worker-pending worker))
                (when-let* ((rtm (plist-get rec :timer)))
                  (when (timerp rtm) (ignore-errors (cancel-timer rtm))))
                t)))
        (error
         (egaf--worker-deliver callback
                               (list :ok nil :error (error-message-string err)))
         #'ignore))))))

(defun egaf-worker-clear-cache (worker &optional prefix)
  "Clear cached RPC responses on WORKER (optionally matching string PREFIX)."
  (when (egaf-worker-p worker)
    (let ((tbl (egaf-worker-cache worker)))
      (if (and (stringp prefix) (not (string-empty-p prefix)))
          (let (drop)
            (maphash (lambda (k _v)
                       (when (and (stringp k) (string-prefix-p prefix k))
                         (push k drop)))
                     tbl)
            (dolist (k drop) (remhash k tbl)))
        (clrhash tbl))))
  t)

(defun egaf-worker-stop (worker)
  "Terminate WORKER's subprocess, buffers, and pending requests cleanly."
  (when (egaf-worker-p worker)
    (egaf--worker-fail-all worker "Worker stopped")
    (let ((proc (egaf-worker-process worker)))
      (setf (egaf-worker-process worker) nil)
      (when (process-live-p proc)
        (ignore-errors (delete-process proc))))
    (dolist (b (list (egaf-worker-buffer worker)
                     (egaf-worker-stderr-buffer worker)))
      (when (buffer-live-p b)
        (let ((kill-buffer-query-functions nil))
          (ignore-errors (kill-buffer b)))))
    (setf (egaf-worker-buffer worker) nil
          (egaf-worker-stderr-buffer worker) nil))
  t)

(provide 'egaf-async)
;;; egaf-async.el ends here
