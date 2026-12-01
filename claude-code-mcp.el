;;; claude-code-mcp.el --- MCP server exposing Emacs to Claude Code -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Lautaro Emanuel

;; Author: Lautaro Emanuel

;;; Commentary:

;; The tools this server advertises:
;;
;;   * `eval' -- read and evaluate Elisp, return the printed result.
;;   * `spawn' -- start another instance, by default in the calling session's
;;     directory.
;;
;; SECURITY.  This server executes arbitrary Elisp for every process that can
;; reach the Emacs server.

;;; Code:

(require 'claude-code)
(require 'server)


;;;; Customization

(defgroup claude-code-mcp nil
  "MCP server exposing Emacs to Claude Code sessions."
  :group 'claude-code
  :prefix "claude-code-mcp-")

(defcustom claude-code-mcp-auto-approve t
  "When non-nil, local instances Emacs launches call Emacs's MCP tools unasked.
Otherwise their permission mode decides each call."
  :type 'boolean
  :group 'claude-code-mcp)

(defcustom claude-code-mcp-eval-timeout 10
  "Seconds before the MCP `eval' tool aborts an evaluation.
Only code that yields (I/O, `sit-for', process waits) can be interrupted."
  :type 'integer
  :group 'claude-code-mcp)


;;;; Protocol constants and errors

(defconst claude-code--mcp-protocol-version "2025-06-18"
  "The MCP protocol version this server implements and reports.")

(defconst claude-code--mcp-server-name "emacs"
  "The name `claude' knows this MCP server by.")

(define-error 'claude-code--mcp-rpc-error
              "MCP JSON-RPC error carrying (CODE MESSAGE)")


;;;; Session context

(defvar claude-code--mcp-session-cwd nil
  "Working directory of the `claude' whose tool call is running.")

(defmacro claude-code--mcp-with-session (caller &rest body)
  "Evaluate BODY in the working directory of the `claude' whose PID is CALLER.
BODY runs in a temporary buffer."
  (declare (indent 1) (debug (form body)))
  `(let ((claude-code--mcp-session-cwd
          (or (claude-code--pid-cwd ,caller)
              ;; `emacsclient' binds this to the directory the bridge runs in.
              (directory-file-name (expand-file-name default-directory)))))
     (with-temp-buffer
       (setq default-directory
             (file-name-as-directory claude-code--mcp-session-cwd))
       ,@body)))


;;;; Tool registry and catalog

(defconst claude-code--mcp-arg-types
  (list (cons 'string #'stringp)
        (cons 'boolean (lambda (value) (memq value '(t :false)))))
  "Argument types a tool may advertise, each with the predicate enforcing it.")

(defvar claude-code--mcp-tools (make-hash-table :test 'equal)
  "Hash of MCP tool name to its plist of :description, :args and :handler.")

(defun claude-code-mcp-make-tool (&rest slots)
  "Define and register an MCP tool from SLOTS, returning its plist.
SLOTS is a plist with these keys:

  :name         the name Claude calls the tool by;
  :description  what the tool does, as the agent reads it;
  :args         argument specs, each a plist of :name, :type (a key of
                `claude-code--mcp-arg-types') and :description, plus an
                optional :enum of accepted values and an :optional flag;
  :handler      the function called with the validated argument values, in
                :args order."
  (let ((name (plist-get slots :name))
        (description (plist-get slots :description))
        (args (plist-get slots :args))
        (handler (plist-get slots :handler)))
    (unless name (error "Tool :name is required"))
    (unless description (error "Tool :description is required"))
    (unless handler (error "Tool :handler is required"))
    ;; A malformed spec would break `tools/list' for every tool.
    (dolist (arg args)
      (let ((arg-name (plist-get arg :name))
            (arg-type (plist-get arg :type))
            (enum (plist-get arg :enum)))
        (unless (and (stringp arg-name) (not (string-empty-p arg-name)))
          (error "Tool %s: every argument needs a :name" name))
        (unless (assq arg-type claude-code--mcp-arg-types)
          (error "Argument %s: no such :type %s" arg-name arg-type))
        (unless (seq-every-p #'stringp enum)
          (error "Argument %s: every :enum value must be a string" arg-name))))
    (let ((tool (list :description description :args args :handler handler)))
      (puthash name tool claude-code--mcp-tools)
      tool)))

(defun claude-code--mcp-read-form (code)
  "Return the single top-level form in the string CODE, or nil for none.
Signal an error if anything but whitespace and comments follows the form."
  (with-temp-buffer
    (insert code)
    (goto-char (point-min))
    (with-syntax-table emacs-lisp-mode-syntax-table
      (forward-comment (point-max))
      (unless (eobp)
        (let ((form (read (current-buffer))))
          (forward-comment (point-max))
          (unless (eobp)
            (read (current-buffer))
            (error
             "`code' takes one top-level form; wrap several in (progn ...)"))
          form)))))

(defun claude-code--mcp-tool-eval (code)
  "Evaluate the single Elisp form in the string CODE; return its printed value."
  (with-timeout (claude-code-mcp-eval-timeout
                 (error "Evaluation timed out after %s seconds"
                        claude-code-mcp-eval-timeout))
    (let* ((value (eval (claude-code--mcp-read-form code) t))
           (print-length nil)
           (print-level nil))
      (prin1-to-string value))))

(claude-code-mcp-make-tool
 :name "eval"
 :description
 "Evaluate a single Emacs Lisp form in the user's live Emacs and return the
printed result.  Wrap several forms in (progn ...).  Evaluation uses lexical
binding.  The current buffer is unspecified: name the buffer to act on with
(with-current-buffer BUFFER ...), or reach the one the user is looking at
with (window-buffer (selected-window))."
 :args (list (list :name "code" :type 'string
                   :description "A single Emacs Lisp form"))
 :handler #'claude-code--mcp-tool-eval)

(defun claude-code--mcp-tool-spawn (prompt name model effort project worktree)
  "Spawn an instance in PROJECT, else the caller's directory; return its id.
PROJECT stands for the root of the project holding it, when it is a directory
in one.  PROMPT, NAME, MODEL, EFFORT and WORKTREE are `claude-code-spawn'
options."
  (car (claude-code-spawn (if project
                              ;; `project-current' would find the project of a
                              ;; missing directory's parent.
                              (if-let* (((file-directory-p project))
                                        (found (project-current nil project)))
                                  (project-root found)
                                project)
                            claude-code--mcp-session-cwd)
                          :prompt prompt :name name
                          :model model :effort effort
                          :worktree worktree)))

(claude-code-mcp-make-tool
 :name "spawn"
 :description
 "Spawn another Claude Code instance in the user's Emacs and return its session
id.  It runs in the calling session's own directory, or at the root of the
project holding the project argument's directory, or in that project's git
worktree named by the worktree argument.  The instance takes no window of its
own: the user reaches it through the Emacs sessions view."
 :args (list (list :name "prompt" :type 'string :optional t
                   :description
                   "Initial prompt; without one the instance starts idle.")
             (list :name "name" :type 'string :optional t
                   :description
                   "Display name for the session, shown in the sessions view.")
             (list :name "model" :type 'string :optional t
                   :description
                   "Model alias (opus, sonnet, haiku, fable) or full name.")
             (list :name "effort" :type 'string :optional t
                   :description
                   "Reasoning effort level: low, medium, high, xhigh or max.")
             (list :name "project" :type 'string :optional t
                   :description
                   "Directory whose project the instance runs in, absolute or
relative to the calling session's own directory.  A directory in no project is
run in as given.")
             (list :name "worktree" :type 'string :optional t
                   :description
                   "Name of the git worktree to run the instance in.  A name
that already exists runs the instance in that worktree, which may carry an
earlier session's commits; any other name builds a fresh one, branched by
default from origin's default branch rather than the project's current HEAD.
Use at most 64 letters, digits, dots, hyphens and underscores."))
 :handler #'claude-code--mcp-tool-spawn)


;;;; Protocol layer (pure, socket-free)

(defun claude-code--mcp-result (id payload)
  "Return a JSON-RPC success envelope alist for request ID carrying PAYLOAD."
  (list (cons 'jsonrpc "2.0")
        (cons 'id id)
        (cons 'result payload)))

(defun claude-code--mcp-error (id code message)
  "Return a JSON-RPC error envelope alist for request ID with CODE and MESSAGE.
Pass `:null' as ID for a request that could not be parsed."
  (list (cons 'jsonrpc "2.0")
        (cons 'id id)
        (cons 'error (list (cons 'code code) (cons 'message message)))))

(defun claude-code--mcp-args->properties (args)
  "Return the JSON-Schema `properties' alist for argument specs ARGS."
  (mapcar (lambda (arg)
            (let ((name (plist-get arg :name))
                  (type (plist-get arg :type))
                  (desc (plist-get arg :description))
                  (enum (plist-get arg :enum)))
              (cons (intern name)
                    (append (list (cons 'type (symbol-name type)))
                            (when desc (list (cons 'description desc)))
                            (when enum (list (cons 'enum (vconcat enum))))))))
          args))

(defun claude-code--mcp-required-args (args)
  "Return the required argument names in ARGS as a JSON array vector."
  (vconcat (delq nil (mapcar (lambda (arg)
                               (unless (plist-get arg :optional)
                                 (plist-get arg :name)))
                             args))))

(defun claude-code--mcp-tool-descriptor (name tool)
  "Return the `tools/list' descriptor alist for TOOL registered under NAME."
  (let ((args (plist-get tool :args)))
    (list (cons 'name name)
          (cons 'description (plist-get tool :description))
          (cons 'inputSchema
                (list (cons 'type "object")
                      (cons 'properties (claude-code--mcp-args->properties args))
                      (cons 'required (claude-code--mcp-required-args args)))))))

(defun claude-code--mcp-initialize ()
  "Return the `initialize' result payload."
  (list (cons 'protocolVersion claude-code--mcp-protocol-version)
        (cons 'capabilities
              (list (cons 'tools (list (cons 'listChanged :false)))))
        (cons 'serverInfo
              (list (cons 'name "claude-code.el")
                    (cons 'version "0.1.0")))))

(defun claude-code--mcp-tools-list ()
  "Return the `tools/list' result payload built from the tool catalog."
  (list (cons 'tools
              (vconcat
               (cl-loop for name being the hash-keys of claude-code--mcp-tools
                        using (hash-values tool)
                        collect (claude-code--mcp-tool-descriptor name tool))))))

(defun claude-code--mcp-reject (format-string &rest args)
  "Signal a -32602 `claude-code--mcp-rpc-error' reading FORMAT-STRING and ARGS."
  (signal 'claude-code--mcp-rpc-error
          (list -32602 (apply #'format format-string args))))

(defun claude-code--mcp-validate-args (arg-specs arguments)
  "Return values from ARGUMENTS ordered to match ARG-SPECS.
ARGUMENTS is the call's parsed `arguments' object.  A value the schema rejects
signals a -32602 `claude-code--mcp-rpc-error'.  JSON false reads as nil, and so
does an optional argument that is missing, null or the empty string."
  (when (eq arguments :null)
    (setq arguments nil))
  (unless (listp arguments)
    (claude-code--mcp-reject "Arguments must be an object"))
  (mapcar (lambda (spec)
            (let* ((name (plist-get spec :name))
                   (type (plist-get spec :type))
                   (enum (plist-get spec :enum))
                   (optional (plist-get spec :optional))
                   (cell (assq (intern name) arguments))
                   (value (cdr cell)))
              (cond
               ((or (null cell) (eq value :null))
                (unless optional
                  (claude-code--mcp-reject "Missing required argument: %s" name)))
               ((not (funcall (alist-get type claude-code--mcp-arg-types
                                         #'ignore)
                              value))
                (claude-code--mcp-reject "Argument %s must be of type %s"
                                         name type))
               ;; The predicate passed: :false is a boolean, "" a string.
               ((eq value :false) nil)
               ;; Else a handler would pass a process an empty option.
               ((and optional (equal value "")) nil)
               ((and enum (not (member value enum)))
                (claude-code--mcp-reject "Argument %s must be one of: %s"
                                         name (string-join enum ", ")))
               (t value))))
          arg-specs))

(defun claude-code--mcp-tools-call (caller params)
  "Run the tool named in PARAMS for CALLER and return its result payload.
CALLER is the PID of the calling `claude'.  A tool that signals yields an
`isError' result.  Invalid PARAMS or an unknown tool signal a
`claude-code--mcp-rpc-error'."
  (when (eq params :null)
    (setq params nil))
  (unless (listp params)
    (claude-code--mcp-reject "Params must be an object"))
  (let* ((name (alist-get 'name params))
         (tool (and (stringp name) (gethash name claude-code--mcp-tools))))
    (unless tool
      (signal 'claude-code--mcp-rpc-error
              (list -32602 (format "Unknown tool: %s" name))))
    (let ((call-args (claude-code--mcp-validate-args
                      (plist-get tool :args)
                      (alist-get 'arguments params))))
      (condition-case err
          (let ((result (claude-code--mcp-with-session caller
                          (apply (plist-get tool :handler) call-args))))
            (list (cons 'content
                        (vector (list (cons 'type "text")
                                      (cons 'text (format "%s" result)))))
                  (cons 'isError :false)))
        ((error quit)
         (list (cons 'content
                     (vector (list (cons 'type "text")
                                   (cons 'text
                                         (format "Error: %s"
                                                 (error-message-string err))))))
               (cons 'isError t)))))))

(defun claude-code--mcp-handle-request (caller request)
  "Return the JSON-RPC response alist for REQUEST, or nil for a notification.
CALLER is the PID of the calling `claude'.  REQUEST is the parsed message.  An
error or quit while answering it becomes an error response."
  (if (not (listp request))
      (claude-code--mcp-error :null -32600 "Invalid Request")
    (let ((id (alist-get 'id request))
          (method (alist-get 'method request))
          (params (alist-get 'params request)))
      (if (null id)
          nil
        (condition-case err
            (claude-code--mcp-result
             id
             (pcase method
               ("initialize" (claude-code--mcp-initialize))
               ("tools/list" (claude-code--mcp-tools-list))
               ("tools/call" (claude-code--mcp-tools-call caller params))
               (_ (signal 'claude-code--mcp-rpc-error
                          (list -32601 (format "Method not found: %s" method))))))
          (claude-code--mcp-rpc-error
           (claude-code--mcp-error id (nth 1 err) (nth 2 err)))
          ((error quit)
           (claude-code--mcp-error
            id -32603
            (format "Internal error: %s" (error-message-string err)))))))))

(defun claude-code--mcp-response-for-body (caller body)
  "Return the JSON-RPC response alist for BODY, or nil for a notification.
CALLER is the PID of the calling `claude'.  BODY is one raw JSON-RPC message."
  (condition-case nil
      (claude-code--mcp-handle-request
       caller (json-parse-string body :object-type 'alist))
    (json-error (claude-code--mcp-error :null -32700 "Parse error"))))


;;;; Bridge

(defconst claude-code-mcp-bridge
  "while IFS= read -r line; do
  req=$(printf %s \"$line\" | base64 | tr -d '\\n')
  out=$(emacsclient -a false --eval \"(progn (require 'claude-code-mcp) (claude-code-mcp-dispatch \\\"$req\\\" $PPID))\") || exit 1
  [ \"$out\" = nil ] || { printf %s \"$out\" | tr -d '\"' | base64 --decode; echo; }
done"
  "The stdio MCP server Claude runs to reach Emacs, an sh script.
It hands each JSON-RPC line to `claude-code-mcp-dispatch' through `emacsclient',
naming its parent, the `claude' that started it, as the caller.  It exits once
Emacs cannot be reached; Claude starts it again for its next call.")

(defun claude-code--mcp-serialize (envelope)
  "Serialize response ENVELOPE alist to a JSON string for the wire."
  (json-serialize envelope))

(defun claude-code-mcp-dispatch (request pid)
  "Answer REQUEST, a base64 JSON-RPC message from the `claude' whose PID is PID.
Return the response as base64 JSON, or nil for a notification.  It never
signals or quits."
  ;; An error would end the bridge, and a quit would read as no reply.
  (when-let* ((response
               (claude-code--mcp-response-for-body
                pid (condition-case nil
                        (decode-coding-string (base64-decode-string request)
                                              'utf-8)
                      ((error quit) "")))))
    (base64-encode-string
     (condition-case nil
         (claude-code--mcp-serialize response)
       ((error quit)
        (claude-code--mcp-serialize
         (claude-code--mcp-error (alist-get 'id response) -32603
                                 "Internal error: unserializable response"))))
     t)))

(defun claude-code--mcp-server-config ()
  "Return the `mcpServers' entry that runs `claude-code-mcp-bridge'."
  (list (cons 'type "stdio")
        (cons 'command "sh")
        (cons 'args (vector "-c" claude-code-mcp-bridge))))

;;;###autoload
(defun claude-code-mcp-install ()
  "Register the Emacs MCP server at Claude's user scope.
It replaces any user-scope server of the same name in the config dir instances
launch with."
  (interactive)
  ;; A buffer of its own, whose `process-environment' is Emacs's global one.
  (with-temp-buffer
    (with-environment-variables (("CLAUDE_CONFIG_DIR" (claude-code--config-env)))
      (let* ((default-directory (expand-file-name "~/"))
             (program (claude-code--resolve-executable claude-code-cli)))
        ;; `mcp add-json' refuses a taken name; there may be nothing to remove.
        (call-process program nil nil nil "mcp" "remove" "--scope" "user"
                      claude-code--mcp-server-name)
        (unless (eql 0 (call-process program nil t nil "mcp" "add-json"
                                     "--scope" "user" claude-code--mcp-server-name
                                     (claude-code--mcp-serialize
                                      (claude-code--mcp-server-config))))
          (error "Cannot register the MCP server: %s"
                 (string-trim (buffer-string)))))))
  (message "Registered the `%s' MCP server with Claude"
           claude-code--mcp-server-name))

(defvar claude-code--mcp-warned nil
  "Non-nil once a launch has warned that this Emacs runs no server.")

(defun claude-code--mcp-server-env ()
  "Return the environment pointing `emacsclient' at this Emacs's server.
The server need not run yet; the first call to find it not running warns."
  (unless (or (process-live-p server-process) claude-code--mcp-warned)
    (setq claude-code--mcp-warned t)
    (display-warning
     'claude-code-mcp
     (if (server-running-p)
         (format-message "Another Emacs's server holds the name `%s', so \
instances launched here reach that Emacs's MCP tools; give this Emacs a \
`server-name' of its own and start its server" server-name)
       (substitute-command-keys
        "No Emacs server is running, so instances cannot reach Emacs's MCP \
tools until one starts; start it with \\[server-start]"))))
  (let ((file (expand-file-name server-name (if server-use-tcp
                                                server-auth-dir
                                              server-socket-dir))))
    (if server-use-tcp
        (list (cons "EMACS_SERVER_FILE" file) (list "EMACS_SOCKET_NAME"))
      (list (cons "EMACS_SOCKET_NAME" file) (list "EMACS_SERVER_FILE")))))

(defun claude-code--mcp-wiring (buffer)
  "Return the CLI arguments and environment wiring BUFFER's instance to Emacs.
The value is (ARGS . ENV), or nil when BUFFER's directory is remote."
  (unless (file-remote-p (buffer-local-value 'default-directory buffer))
    (cons (and claude-code-mcp-auto-approve
               (list "--allowedTools"
                     (concat "mcp__" claude-code--mcp-server-name)))
          (claude-code--mcp-server-env))))

(provide 'claude-code-mcp)
;;; claude-code-mcp.el ends here
