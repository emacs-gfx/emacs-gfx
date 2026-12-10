;;; egfx-browser-login.el --- Manual login fill from auth-source -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Fill a page's login form from `auth-source', only when the user asks:
;;   - scheme rule: https pages, plus loopback http (localhost, 127.0.0.1, [::1])
;;   - host matching: the exact host, then each parent domain down to the
;;     registrable domain from `url-domain', never a public suffix
;;   - entry choice, with a per-tab memory so two-step logins fill twice
;;     without asking again
;; `auth-source' is only read (`:create nil'); nothing is ever saved.
;; `egfx-browser-fill-login' is the only entry point, run by key or menu.

;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)
(require 'url-domsuf)
(require 'json)
(require 'egfx-browser-backend)

(defvar egfx-browser--url)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser--enter-input-focus "egfx-browser-app" ())

(defconst egfx-browser--login-loopback-regexp
  "\\`http://\\(?:localhost\\|127\\.0\\.0\\.1\\|\\[::1\\]\\)\\(?::[0-9]*\\)?\\(?:[/?#]\\|\\'\\)"
  "Regexp matching plain-http URLs on the loopback interface.
The authority must end right after the host and an optional port, so a
userinfo URL such as http://localhost:80@example.com/ never matches.
Shared by the padlock state and the login fill scheme rule.")

(define-error 'egfx-browser-login-lookup-failed "auth-source lookup failed")

(defconst egfx-browser--login-memory-ttl 300
  "Seconds a tab remembers the login entry chosen for a domain.")

(defvar-local egfx-browser--login-memory nil
  "Login entry chosen in this tab, as (:domain D :host H :user U :time TIME).
Never holds the secret, which is re-read from `auth-source' at fill time.")

(defvar egfx-browser--login-last-user nil
  "Alist of (HOST . USER) last chosen for each host, for this session only.")

(defun egfx-browser--login-secure-url-p (url)
  "Return non-nil when URL may receive filled credentials.
That is an https URL with a host, or a loopback http URL."
  (and (stringp url)
       (or (and (string-prefix-p "https://" (downcase url))
                (let ((host (url-host (url-generic-parse-url url))))
                  (and (stringp host) (not (string-empty-p host)))))
           (let ((case-fold-search t))
             (and (string-match-p egfx-browser--login-loopback-regexp url) t)))))

(defun egfx-browser--login-candidate-hosts (host)
  "Return the hosts to look up for HOST, most specific first.
The list runs from HOST down to its registrable domain from `url-domain'.
A host without one (loopback, an IP address, a single label) is looked up
as itself only."
  (let* ((host (downcase host))
         (domain (url-domain (url-generic-parse-url (concat "https://" host)))))
    (if (not (and domain
                  (or (equal host domain)
                      (string-suffix-p (concat "." domain) host))))
        (list host)
      (let ((h host) (hosts nil))
        (push h hosts)
        (while (not (equal h domain))
          (setq h (substring h (1+ (string-search "." h))))
          (push h hosts))
        (nreverse hosts)))))

(defun egfx-browser--login-registrable-domain (host)
  "Return the registrable domain of HOST, or HOST itself when it has none."
  (car (last (egfx-browser--login-candidate-hosts host))))

(defun egfx-browser--login-search (host)
  "Return the `auth-source' entries matching HOST, most specific host first.
Each entry is a plist (:host H :user U :secret S), one per host and user.
Return nil when nothing matches.  An error from the lookup signals
`egfx-browser-login-lookup-failed', without its data, which could carry
secrets; `quit' passes through."
  (condition-case nil
      (let ((seen nil) (entries nil))
        (dolist (h (egfx-browser--login-candidate-hosts host))
          (dolist (found (auth-source-search :host h :max 50
                                             :require '(:secret)
                                             :create nil))
            (let* ((user (or (plist-get found :user) ""))
                   (key (cons h user)))
              (unless (member key seen)
                (push key seen)
                (push (list :host h :user user
                            :secret (plist-get found :secret))
                      entries)))))
        (nreverse entries))
    (error (signal 'egfx-browser-login-lookup-failed nil))))

(defun egfx-browser--login-secret (entry)
  "Return the password string of login ENTRY, or nil when it has none."
  (let* ((s (plist-get entry :secret))
         (value (if (functionp s) (funcall s) s)))
    (and (stringp value) value)))

(defun egfx-browser--login-remember (domain host user)
  "Remember HOST and USER as this tab's login choice for DOMAIN."
  (setq egfx-browser--login-memory
        (list :domain domain :host host :user user :time (float-time))))

(defun egfx-browser--login-recall (domain)
  "Return this tab's remembered (HOST . USER) for DOMAIN, or nil.
A memory for another domain, or older than
`egfx-browser--login-memory-ttl' seconds, is forgotten."
  (let ((m egfx-browser--login-memory))
    (if (and m
             (equal (plist-get m :domain) domain)
             (< (float-time (time-since (plist-get m :time)))
                egfx-browser--login-memory-ttl))
        (cons (plist-get m :host) (plist-get m :user))
      (setq egfx-browser--login-memory nil))))

(defun egfx-browser--login-fill-script (user secret want-user want-pass protocol host)
  "Build the JS that fills login fields with USER and SECRET.
WANT-USER and WANT-PASS say which of the two to fill when present.
PROTOCOL (such as \"https:\") and HOST name the page the entry was chosen
for; on any other page the script touches nothing and returns `moved'.
Otherwise the script searches the top frame and same-origin iframes, sets
values through the native value setter, never submits, and returns only a
two-character string of `1' and `0' flags saying whether it filled the
username and the password, built by hand rather than with the page's
`JSON'."
  (format
   "(function(user,pass,wantUser,wantPass,expProto,expHost){
if(location.protocol!==expProto||location.hostname!==expHost)return 'moved';
function visible(el){
  if(!el||el.disabled||el.readOnly||el.type==='hidden')return false;
  return el.offsetParent!==null||el.getClientRects().length>0;
}
function hint(el,tok){
  return (' '+(el.getAttribute('autocomplete')||'').toLowerCase()+' ').indexOf(' '+tok+' ')>=0;
}
function textLike(el){return el.type==='text'||el.type==='email'||el.type==='tel';}
function find(doc){
  var inputs=Array.prototype.slice.call(doc.querySelectorAll('input')).filter(visible);
  var pws=inputs.filter(function(el){return el.type==='password';});
  var pw=pws.filter(function(el){return hint(el,'current-password');})[0]
    ||pws.filter(function(el){return !hint(el,'new-password');})[0]
    ||pws[0]||null;
  var u=inputs.filter(function(el){return el.type!=='password'&&hint(el,'username');})[0]||null;
  if(!u&&pw){
    for(var i=inputs.indexOf(pw)-1;i>=0;i--){
      var el=inputs[i];
      if(textLike(el)&&(!pw.form||el.form===pw.form)){u=el;break;}
    }
  }else if(!u){
    u=inputs.filter(function(el){
      return textLike(el)&&(el.type==='email'||/user|login|email|account/i.test((el.name||'')+' '+(el.id||'')));
    })[0]||null;
  }
  return {user:u,pass:pw};
}
function setValue(el,val){
  var win=el.ownerDocument.defaultView||window;
  var desc=Object.getOwnPropertyDescriptor(win.HTMLInputElement.prototype,'value');
  if(desc&&desc.set)desc.set.call(el,val);else el.value=val;
  el.dispatchEvent(new Event('input',{bubbles:true}));
  el.dispatchEvent(new Event('change',{bubbles:true}));
}
var docs=[document];
var frames=document.querySelectorAll('iframe,frame');
for(var i=0;i<frames.length;i++){
  try{var d=frames[i].contentDocument;if(d&&d.documentElement)docs.push(d);}catch(e){}
}
var f={user:null,pass:null};
for(var j=0;j<docs.length;j++){
  f=find(docs[j]);
  if(f.user||f.pass)break;
}
var filledUser=false,filledPass=false,last=null;
if(wantUser&&f.user){setValue(f.user,user);filledUser=true;last=f.user;}
if(wantPass&&f.pass){setValue(f.pass,pass);filledPass=true;last=f.pass;}
if(last){try{last.focus();}catch(e){}}
return (filledUser?'1':'0')+(filledPass?'1':'0');
})(%s,%s,%s,%s,%s,%s);"
   (json-encode user)
   (json-encode secret)
   (if want-user "true" "false")
   (if want-pass "true" "false")
   (json-encode protocol)
   (json-encode host)))

(defun egfx-browser--login-label (entry)
  "Return the `user@host' completion label of login ENTRY."
  (format "%s@%s" (plist-get entry :user) (plist-get entry :host)))

(defun egfx-browser--login-completion-table (labels)
  "Return a completion table over LABELS that keeps their order."
  (lambda (string pred action)
    (if (eq action 'metadata)
        '(metadata (display-sort-function . identity)
                   (cycle-sort-function . identity))
      (complete-with-action action labels string pred))))

(defun egfx-browser--login-read-entry (prompt entries &optional default extra)
  "Read one of login ENTRIES with `completing-read' under PROMPT.
Entries are offered as `user@host' labels in their order, with DEFAULT
preselected.  EXTRA, when non-nil, is one more choice after them.  Return
the chosen entry, or nil when the choice names none (EXTRA included)."
  (let* ((labels (mapcar #'egfx-browser--login-label entries))
         (choice (completing-read prompt
                                  (egfx-browser--login-completion-table
                                   (if extra (append labels (list extra)) labels))
                                  nil t nil nil default)))
    (cl-find choice entries :key #'egfx-browser--login-label :test #'equal)))

(defun egfx-browser--login-choose (page-host entries)
  "Return the login entry to use for PAGE-HOST among ENTRIES.
One entry is used directly; several are offered with `completing-read',
most specific host first, the user last chosen for PAGE-HOST as default."
  (if (null (cdr entries))
      (car entries)
    (let* ((last-user (alist-get page-host egfx-browser--login-last-user
                                 nil nil #'equal))
           (default (and last-user
                         (cl-loop for e in entries
                                  when (equal (plist-get e :user) last-user)
                                  return (egfx-browser--login-label e)))))
      (or (egfx-browser--login-read-entry "Fill login for: " entries default)
          (user-error "No login entry chosen")))))

(defun egfx-browser--login-filled-p (ok value)
  "Return non-nil when the fill script's OK and VALUE say it filled a field."
  (and ok (member value '("11" "10" "01")) t))

(defun egfx-browser--login-report (label where ok value)
  "Report the fill script's result for LABEL from OK and VALUE.
WHERE is a suffix naming the page host when it differs from the entry's
host, else the empty string.  Never echoes VALUE itself, which comes from
the page."
  (let ((flags (and ok (stringp value) value)))
    (cond
     ((not ok) (egfx-browser--notify "Could not fill login fields"))
     ((equal flags "moved")
      (egfx-browser--notify "Page changed before the fill; nothing filled"))
     ((equal flags "11")
      (egfx-browser--notify "Filled username and password for %s%s" label where))
     ((equal flags "10")
      (egfx-browser--notify "Filled username for %s%s" label where))
     ((equal flags "01")
      (egfx-browser--notify "Filled password for %s%s" label where))
     (t (egfx-browser--notify "No login fields found in the top frame")))))

(defun egfx-browser-fill-login ()
  "Fill the current page's login form from `auth-source'.
Only https pages and loopback http pages are filled.  Entries are looked
up for the page's host and its parent domains down to the registrable
domain; several matches are offered for choice.  The form is never
submitted, and the entry chosen is remembered for this tab and domain
for a few minutes so a two-step login fills without asking again."
  (interactive)
  (egfx-browser--ensure-buffer)
  (unless (egfx-browser--login-secure-url-p egfx-browser--url)
    (user-error "Refusing to fill credentials on an insecure page"))
  (let* ((buf (current-buffer))
         (url egfx-browser--url)
         (protocol (concat (url-type (url-generic-parse-url url)) ":"))
         (host (url-host (url-generic-parse-url url)))
         (domain (egfx-browser--login-registrable-domain host))
         (entries (condition-case nil
                      (egfx-browser--login-search host)
                    (egfx-browser-login-lookup-failed
                     (user-error "auth-source lookup failed")))))
    (unless entries
      (user-error "No auth-source entry for %s" host))
    (let* ((recalled-pair (egfx-browser--login-recall domain))
           (recalled (and recalled-pair
                          (cl-find-if (lambda (e)
                                        (and (equal (plist-get e :host) (car recalled-pair))
                                             (equal (plist-get e :user) (cdr recalled-pair))))
                                      entries)))
           (entry (or recalled (egfx-browser--login-choose host entries)))
           (user (plist-get entry :user))
           (label (egfx-browser--login-label entry))
           (where (if (equal host (plist-get entry :host)) "" (format " on %s" host)))
           (secret (egfx-browser--login-secret entry)))
      (unless secret
        (user-error "auth-source entry has no password"))
      ;; The page may have moved on while the choice or lookup was pending.
      (unless (and (egfx-browser--login-secure-url-p egfx-browser--url)
                   (equal (url-host (url-generic-parse-url egfx-browser--url)) host)
                   (equal (url-type (url-generic-parse-url egfx-browser--url))
                          (url-type (url-generic-parse-url url))))
        (user-error "Page changed while choosing a login; nothing filled"))
      (egfx-browser-eval-js
       (egfx-browser--login-fill-script user secret (not (string-empty-p user)) t
                                        protocol host)
       (lambda (ok value)
         ;; Remember the choice only once something was filled; a recalled
         ;; entry keeps its original time, so the memory never outlives the TTL.
         (when (and (egfx-browser--login-filled-p ok value) (buffer-live-p buf))
           (with-current-buffer buf
             (unless recalled
               (egfx-browser--login-remember domain (plist-get entry :host) user))
             (setf (alist-get host egfx-browser--login-last-user nil nil #'equal) user)
             ;; The script focused the last field it filled; hand OS focus
             ;; back to the page so Return submits, as a click would.
             (when (eq (window-buffer (selected-window)) buf)
               (egfx-browser--enter-input-focus))))
         (egfx-browser--login-report label where ok value)))
      nil)))

(provide 'egfx-browser-login)
;;; egfx-browser-login.el ends here
