;;; egfx-browser-hints.el --- Keyboard link hints, input focus & smart pagination -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Full keyboard browsing extensions for `egfx-browser':
;;   - Prefix-free visual Link Hints (`f' follow/focus, `F' open in background,
;;     `yf' copy link URL) with live transient-map filtering in `[EMACS]' mode
;;   - Primary input focus (`egfx-browser-focus-input') switching directly into
;;     `[WEB]' mode for typing
;;   - Horizontal scrolling (`egfx-browser-scroll-left' / `scroll-right')
;;   - Smart previous/next page detection (`[[' / `]]')

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx-browser-backend)

(defvar egfx-browser-scroll-step)
(defvar egfx-browser--canvas)
(defvar egfx-browser--url)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-name)
(defvar egfx-browser--scroll-x)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-focus-emacs "egfx-browser-app" ())
(declare-function egfx-browser--enter-input-focus "egfx-browser-app" ())
(declare-function egfx-browser--enter-widget-focus "egfx-browser-app" ())
(declare-function egfx-browser-scroll-down "egfx-browser-app" (&optional pixels))
(declare-function egfx-browser-scroll-up "egfx-browser-app" (&optional pixels))
(declare-function egfx-browser--native-scroll "egfx-browser-app" (dx dy &optional page point))
(declare-function egfx-browser--native-scroll-supported-p "egfx-browser-app" ())
(declare-function egfx-browser-scroll-page-down "egfx-browser-app" ())
(declare-function egfx-browser-scroll-page-up "egfx-browser-app" ())
(declare-function egfx-browser-goto "egfx-browser-app" (url-or-query))
(declare-function egfx-browser--open-with-options "egfx-browser-app"
                  (url-or-query &rest opts))

;; ---------------------------------------------------------------------------
;; Customization Variables
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-hint-chars "sadfjklewcmpgh"
  "Alphabet of characters used to generate Link Hints labels.
Characters earlier in the string are preferred for shorter hints."
  :type 'string
  :group 'egfx-browser)

(defcustom egfx-browser-hints-on-scroll 'reposition
  "How active Link Hints respond when the page or an inner container scrolls.
`reposition' updates badge coordinates live via `requestAnimationFrame' and
hides off-screen targets.  `cancel' dismisses hints immediately on scroll."
  :type '(choice (const :tag "Reposition badges live on scroll" reposition)
                 (const :tag "Cancel hints on scroll" cancel))
  :group 'egfx-browser)

(defcustom egfx-browser-next-page-patterns
  '("next" "older" "more" "forward" ">" "»" "›" "→" "下一页" "下页" "后页")
  "Case-insensitive text patterns matched by `egfx-browser-next-page'."
  :type '(repeat string)
  :group 'egfx-browser)

(defcustom egfx-browser-prev-page-patterns
  '("prev" "previous" "newer" "back" "<" "«" "‹" "←" "上一页" "上页" "前页")
  "Case-insensitive text patterns matched by `egfx-browser-prev-page'."
  :type '(repeat string)
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Buffer-local Hint State
;; ---------------------------------------------------------------------------

(defvar-local egfx-browser--hints-state nil
  "Active Link Hints session plist `(:mode SYM :prefix STR :items LIST)'.")

(defvar-local egfx-browser--hints-exit-fn nil
  "Exit function returned by `set-transient-map' for the active hints session.")

;; ---------------------------------------------------------------------------
;; Prefix-free Hint Label Generation
;; ---------------------------------------------------------------------------

(defun egfx-browser--hints-alphabet ()
  "Return deduplicated lowercase alphabet string for Link Hints."
  (let* ((raw (downcase (or egfx-browser-hint-chars "sadfjklewcmpgh")))
         (seen nil)
         (chars nil))
    (dotimes (i (length raw))
      (let ((ch (aref raw i)))
        (when (and (>= ch ?a) (<= ch ?z) (not (memq ch seen)))
          (push ch seen)
          (push ch chars))))
    (if (>= (length chars) 2)
        (apply #'string (nreverse chars))
      "sadfjklewcmpgh")))

(defun egfx-browser--hints-generate-labels (count &optional alphabet)
  "Generate COUNT shortest prefix-free hint labels from ALPHABET."
  (let* ((abc (or alphabet (egfx-browser--hints-alphabet)))
         (n (length abc)))
    (cond
     ((<= count 0) nil)
     ((<= count n)
      (cl-loop for i below count collect (char-to-string (aref abc i))))
     (t
      (let ((q (cl-loop for i below n collect (char-to-string (aref abc i)))))
        (while (< (length q) count)
          (let ((head (pop q)))
            (dotimes (i n)
              (setq q (nconc q (list (concat head (char-to-string (aref abc i)))))))))
        (cl-subseq q 0 count))))))

;; ---------------------------------------------------------------------------
;; Link Hints JavaScript Payloads
;; ---------------------------------------------------------------------------

(defun egfx-browser--hints-collect-script (mode alphabet)
  "Build JS snippet collecting visible interactive elements and rendering hints.
MODE is `follow', `background', `yank', `code', `table', `table-org',
`element', or `element-org'.  ALPHABET is the hint char string."
  (format
   "(function(mode,abc,onScroll){
if(window.__egfxHints&&window.__egfxHints.clear)window.__egfxHints.clear();
var vw=window.innerWidth||document.documentElement.clientWidth||800;
var vh=window.innerHeight||document.documentElement.clientHeight||600;
var isCopyMode=(mode==='code'||mode==='table'||mode==='table-org'||mode==='element'||mode==='element-org');
var sel=mode==='code'
  ?'pre,.CodeMirror-code,.cm-content'
  :(mode==='table'||mode==='table-org')
  ?'table,[role=\"table\"],[role=\"grid\"]'
  :(mode==='element'||mode==='element-org')
  ?'table,[role=\"table\"],[role=\"grid\"],pre,.CodeMirror-code,.cm-content,blockquote,p,li'
  :(mode==='background'||mode==='yank')
  ?'a[href],area[href],[role=\"link\"]'
  :'a[href],area[href],button,input:not([type=\"hidden\"]),textarea,select,summary,'
   +'[role=\"button\"],[role=\"link\"],[role=\"tab\"],[role=\"menuitem\"],'
   +'[role=\"menuitemradio\"],[role=\"menuitemcheckbox\"],[role=\"combobox\"],'
   +'[role=\"slider\"],[role=\"spinbutton\"],[role=\"treeitem\"],[aria-haspopup],'
   +'[role=\"checkbox\"],[role=\"switch\"],[role=\"option\"],'
   +'[contenteditable=\"true\"],[contenteditable=\"\"],[onclick],[tabindex]:not([tabindex=\"-1\"]),label[for]';
var raw=[],seenEl=new Set();
function walkRoot(root,depth){
  if(!root||depth>5||raw.length>=900)return;
  var found;
  try{found=root.querySelectorAll(sel);}catch(e){found=[];}
  for(var i=0;i<found.length&&raw.length<900;i++){
    if(!seenEl.has(found[i])){seenEl.add(found[i]);raw.push(found[i]);}
  }
  var all;
  try{all=root.querySelectorAll('*');}catch(e){all=[];}
  for(var j=0;j<all.length&&raw.length<900;j++){
    if(all[j].shadowRoot)walkRoot(all[j].shadowRoot,depth+1);
  }
}
walkRoot(document,0);
var cand=[],seenRect=[];
function isEdit(el){
  var t=el.tagName;
  if(t==='TEXTAREA'||el.isContentEditable)return true;
  if(t==='INPUT'){
    var ty=(el.type||'text').toLowerCase();
    return ty!=='button'&&ty!=='submit'&&ty!=='reset'&&ty!=='checkbox'
      &&ty!=='radio'&&ty!=='range'&&ty!=='file'&&ty!=='image'&&ty!=='color'
      &&ty!=='date'&&ty!=='time'&&ty!=='datetime-local'&&ty!=='month'&&ty!=='week';
  }
  return false;
}
function isWidget(el){
  var t=el.tagName;
  if(t==='SELECT')return true;
  if(t==='INPUT'){
    var ty=(el.type||'').toLowerCase();
    return ty==='range'||ty==='date'||ty==='time'||ty==='datetime-local'||ty==='month'||ty==='week';
  }
  var r=(el.getAttribute&&el.getAttribute('role')||'').trim().toLowerCase();
  return r==='slider'||r==='spinbutton'||r==='combobox'||r==='listbox'||r==='menu'||r==='tree'||r==='grid'||r==='application';
}
function linkHref(el){
  var p=el;
  while(p&&p.nodeType===1){
    if((p.tagName==='A'||p.tagName==='AREA')&&p.href)return p.href;
    p=p.parentElement||(p.getRootNode&&p.getRootNode().host)||null;
  }
  return el.getAttribute('data-href')||el.src||'';
}
function visRect(el,cw,ch){
  if(!el||!el.isConnected)return null;
  var rects=el.getClientRects();
  for(var j=0;j<rects.length;j++){
    var rc=rects[j];
    if(rc.width>=4&&rc.height>=4&&rc.bottom>0&&rc.top<ch&&rc.right>0&&rc.left<cw)return rc;
  }
  return null;
}
for(var i=0;i<raw.length;i++){
  var el=raw[i];
  if(el.disabled)continue;
  if(el.closest&&el.closest('#__egfx_hints_layer'))continue;
  var cs=window.getComputedStyle(el);
  if(!cs||cs.display==='none'||cs.visibility==='hidden'||parseFloat(cs.opacity)<0.05)continue;
  var r=visRect(el,vw,vh);
  if(!r)continue;
  var ctext='';
  if(isCopyMode){
    var E=window.__egfxClipEngine,g=false;
    var etag=(el.tagName||'').toLowerCase();
    if(etag==='pre'||el.matches('.CodeMirror-code,.cm-content')){
      try{g=!!(E&&typeof E.isGutterCode==='function'&&E.isGutterCode(el));}catch(e){}
      if(g)continue;
    }
    if((mode==='element'||mode==='element-org')&&(etag==='p'||etag==='li')){
      if(el.closest&&el.closest('nav,header,footer,[role=\"navigation\"],[role=\"banner\"],table,[role=\"table\"],[role=\"grid\"],blockquote,pre'))continue;
    }else if(el.parentElement&&el.parentElement.closest(sel)){
      continue;
    }
    ctext=(el.innerText||el.textContent||'').trim();
    if(!ctext||((etag==='p'||etag==='li')&&ctext.length<8))continue;
  }
  var href=linkHref(el);
  if((mode==='background'||mode==='yank')&&!href)continue;
  var dup=false;
  for(var k=0;k<seenRect.length;k++){
    var sr=seenRect[k];
    if(Math.abs(sr.left-r.left)<6&&Math.abs(sr.top-r.top)<6
       &&Math.abs(sr.width-r.width)<10&&Math.abs(sr.height-r.height)<10){dup=true;break;}
  }
  if(dup)continue;
  seenRect.push(r);
  cand.push({el:el,r:r,href:href,edit:isEdit(el),widget:isWidget(el),tag:el.tagName.toLowerCase(),
             text:(isCopyMode?ctext:(el.innerText||el.value||el.getAttribute('aria-label')||el.title||'').trim()).slice(0,60)});
  if(cand.length>=300)break;
}
cand.sort(function(a,b){
  return Math.abs(a.r.top-b.r.top)>6?(a.r.top-b.r.top):(a.r.left-b.r.left);
});
function genLabels(cnt,ch){
  if(cnt<=0)return[];
  var n=ch.length,q=[];
  for(var i=0;i<n;i++)q.push(ch[i]);
  while(q.length<cnt){
    var h=q.shift();
    for(var i=0;i<n;i++)q.push(h+ch[i]);
  }
  return q.slice(0,cnt);
}
var labels=genLabels(cand.length,abc);
var layer=document.createElement('div');
layer.id='__egfx_hints_layer';
layer.style.cssText='position:fixed;left:0;top:0;width:0;height:0;z-index:2147483647;pointer-events:none;';
function placePos(placed,x0,y0,w,h,cw,ch){
  var pad=2;
  function clamp(x,y){
    return {x:Math.max(2,Math.min(cw-w-2,Math.round(x))),
            y:Math.max(2,Math.min(ch-h-2,Math.round(y)))};
  }
  function hit(p){
    for(var j=0;j<placed.length;j++){
      var q=placed[j];
      if(p.x<q.x+q.w+pad&&p.x+w+pad>q.x&&p.y<q.y+q.h+pad&&p.y+h+pad>q.y)return q;
    }
    return null;
  }
  var p=clamp(x0,y0),bl=hit(p);
  if(!bl){placed.push({x:p.x,y:p.y,w:w,h:h});return p;}
  var tries=[
    clamp(bl.x-w-pad,p.y),
    clamp(bl.x+bl.w+pad,p.y),
    clamp(p.x,bl.y-h-pad),
    clamp(p.x,bl.y+bl.h+pad),
    clamp(bl.x+bl.w+pad,bl.y-h-pad),
    clamp(bl.x+bl.w+pad,bl.y+bl.h+pad),
    clamp(bl.x-w-pad,bl.y-h-pad),
    clamp(bl.x-w-pad,bl.y+bl.h+pad)
  ];
  for(var ti=0;ti<tries.length;ti++){
    if(!hit(tries[ti])){placed.push({x:tries[ti].x,y:tries[ti].y,w:w,h:h});return tries[ti];}
  }
  var best=p;
  for(var step=1;step<=4;step++){
    var c1=clamp(p.x+step*(w+pad),p.y);
    if(!hit(c1)){best=c1;break;}
    var c2=clamp(p.x,p.y+step*(h+pad));
    if(!hit(c2)){best=c2;break;}
  }
  placed.push({x:best.x,y:best.y,w:w,h:h});
  return best;
}
var map={},out=[],placedInit=[];
for(var i=0;i<cand.length;i++){
  var c=cand[i],lb=labels[i];
  var bd=document.createElement('div');
  bd.className='__egfx_hint_badge';
  bd.dataset.label=lb;
  var bw=Math.max(18,lb.length*7+11),bh=18;
  var pos=placePos(placedInit,c.r.left,c.r.top,bw,bh,vw,vh);
  bd.style.cssText='position:fixed;left:'+pos.x+'px;top:'+pos.y+'px;padding:1px 4px;'
    +'background:#fde047;color:#111827;border:1px solid #854d0e;border-radius:3px;'
    +'font:700 11px/1.25 ui-monospace,SFMono-Regular,Menlo,monospace;'
    +'text-transform:uppercase;box-shadow:0 1px 3px rgba(0,0,0,0.35);'
    +'letter-spacing:0.4px;white-space:nowrap;';
  bd.textContent=lb;
  layer.appendChild(bd);
  map[lb]={el:c.el,badge:bd,href:c.href,edit:c.edit,widget:c.widget,tag:c.tag,text:c.text,bw:bw,bh:bh};
  out.push({label:lb,href:c.href,edit:c.edit,widget:c.widget,tag:c.tag,text:c.text});
}
var rafId=0;
function reposition(){
  rafId=0;
  var cw=window.innerWidth||document.documentElement.clientWidth||800;
  var ch=window.innerHeight||document.documentElement.clientHeight||600;
  var placed=[];
  for(var k in map){
    var it=map[k],rc=visRect(it.el,cw,ch);
    if(rc){
      var pos=placePos(placed,rc.left,rc.top,it.bw||24,it.bh||18,cw,ch);
      it.badge.style.left=pos.x+'px';
      it.badge.style.top=pos.y+'px';
      it.badge.style.visibility='visible';
    }else{
      it.badge.style.visibility='hidden';
    }
  }
}
function notifyCancel(){
  if(window.__egfxHints)window.__egfxHints.clear();
  if(window.__egfxBridge&&window.__egfxBridge.send)window.__egfxBridge.send('egfx:hints:cancel');
}
function onScrollEv(){
  if(onScroll==='cancel'){notifyCancel();return;}
  if(!rafId)rafId=requestAnimationFrame(reposition);
}
function onClickCancel(){notifyCancel();}
if(out.length>0){
  (document.body||document.documentElement).appendChild(layer);
  window.addEventListener('scroll',onScrollEv,true);
  window.addEventListener('resize',onScrollEv,true);
  document.addEventListener('mousedown',onClickCancel,true);
}
window.__egfxHints={
  mode:mode,map:map,layer:layer,
  reposition:reposition,
  filter:function(pref){
    var p=(pref||'').toLowerCase(),cnt=0;
    for(var k in map){
      var it=map[k];
      if(!p||k.indexOf(p)===0){
        it.badge.style.display='';
        if(p){
          it.badge.innerHTML='<span style=\"opacity:0.42\">'+k.slice(0,p.length)+'</span>'+k.slice(p.length);
        }else{
          it.badge.textContent=k;
        }
        cnt++;
      }else{
        it.badge.style.display='none';
      }
    }
    return cnt;
  },
  activate:function(lb,mOverride){
    var m=mOverride||mode;
    var it=map[(lb||'').toLowerCase()];
    this.clear();
    if(!it||!it.el)return JSON.stringify({ok:false});
    var el=it.el;
    if(m==='code'){
      var E=window.__egfxClipEngine;
      var code=null;
      try{if(E&&typeof E.codeText==='function')code=E.codeText(el);}catch(e){}
      if(typeof code!=='string')code=el.innerText||el.textContent||'';
      return JSON.stringify({ok:true,action:'code',code:code,text:it.text});
    }
    if(m==='table'||m==='table-org'||m==='element'||m==='element-org'){
      var E2=window.__egfxClipEngine;
      var fmt=(m==='table-org'||m==='element-org')?'org':'markdown';
      var res=null;
      try{if(E2&&typeof E2.elementText==='function')res=E2.elementText(el,fmt);}catch(e){}
      var outTxt=(res&&typeof res.text==='string'&&res.text)?res.text:(el.innerText||el.textContent||'').trim();
      var knd=(res&&res.kind)||(el.tagName||'element').toLowerCase();
      return JSON.stringify({ok:true,action:m,kind:knd,format:fmt,content:outTxt,text:it.text});
    }
    try{el.scrollIntoView({block:'nearest',inline:'nearest'});}catch(e){}
    if(m==='follow'){
      if(window.__egfxBridge&&window.__egfxBridge.markUserAct)window.__egfxBridge.markUserAct();
      if(it.edit){
        window.__egfxFocusTarget=el;
        return JSON.stringify({ok:true,action:'focus',edit:true,widget:false,href:it.href,text:it.text});
      }
      if(it.widget){
        window.__egfxFocusTarget=el;
        return JSON.stringify({ok:true,action:'focus',edit:false,widget:true,href:it.href,text:it.text});
      }
      try{el.focus();}catch(e){}
      try{el.click();}catch(e){
        try{el.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,view:window}));}catch(e2){}
      }
      setTimeout(function(){if(window.__egfxBridge&&window.__egfxBridge.syncState)window.__egfxBridge.syncState();},45);
      return JSON.stringify({ok:true,action:'click',edit:false,widget:false,href:it.href,text:it.text});
    }
    return JSON.stringify({ok:true,action:m,edit:false,href:it.href,text:it.text});
  },
  clear:function(){
    if(rafId){cancelAnimationFrame(rafId);rafId=0;}
    window.removeEventListener('scroll',onScrollEv,true);
    window.removeEventListener('resize',onScrollEv,true);
    document.removeEventListener('mousedown',onClickCancel,true);
    try{var l=document.getElementById('__egfx_hints_layer');if(l&&l.parentNode)l.parentNode.removeChild(l);}catch(e){}
    window.__egfxHints=null;
  }
};
return JSON.stringify(out);
})(%s,%s,%s);"
   (json-encode (symbol-name mode))
   (json-encode alphabet)
   (json-encode (symbol-name (or egfx-browser-hints-on-scroll 'reposition)))))

;; ---------------------------------------------------------------------------
;; Transient-Map Hint Loop
;; ---------------------------------------------------------------------------

(defun egfx-browser--hints-clear-overlay (&optional buffer)
  "Remove any active Link Hints DOM overlay and transient map in BUFFER."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((exit egfx-browser--hints-exit-fn))
          (setq egfx-browser--hints-state nil
                egfx-browser--hints-exit-fn nil)
          (when (functionp exit)
            (funcall exit)))
        (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--canvas)
          (egfx-browser-eval-js
           "window.__egfxHints&&window.__egfxHints.clear();"))))))

(defun egfx-browser--hints-cancel-local (&optional buffer)
  "Exit the Emacs transient hint map for BUFFER after JS dismissed hints."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((exit egfx-browser--hints-exit-fn))
          (setq egfx-browser--hints-state nil
                egfx-browser--hints-exit-fn nil)
          (when (functionp exit)
            (funcall exit)))))))

(defun egfx-browser--hints-activate-label (label &optional mode-override)
  "Activate Link Hint LABEL in the current browser buffer."
  (let* ((buf (current-buffer))
         (st egfx-browser--hints-state)
         (mode (or mode-override (plist-get st :mode) 'follow))
         (exit-fn egfx-browser--hints-exit-fn))
    (setq egfx-browser--hints-state nil
          egfx-browser--hints-exit-fn nil)
    (when (functionp exit-fn)
      (funcall exit-fn))
    (egfx-browser-eval-js
     (format "(window.__egfxHints&&window.__egfxHints.activate(%s,%s))||''"
             (json-encode (downcase label))
             (json-encode (symbol-name mode)))
     (lambda (ok val)
       (when (buffer-live-p buf)
         (with-current-buffer buf
           (let* ((parsed (and ok (stringp val) (not (string-empty-p val))
                               (ignore-errors (json-parse-string val :object-type 'plist))))
                  (href (and (listp parsed) (plist-get parsed :href)))
                  (edit (and (listp parsed) (eq (plist-get parsed :edit) t)))
                  (widget (and (listp parsed) (eq (plist-get parsed :widget) t)))
                  (text (and (listp parsed) (plist-get parsed :text))))
             (pcase mode
               ('follow
                (cond
                 (edit
                  (egfx-browser--enter-input-focus)
                  (egfx-browser-eval-js
                   "(function(){var el=window.__egfxFocusTarget;window.__egfxFocusTarget=null;if(!el)return;window.__egfxLastEditable=el;try{el.focus();}catch(e){}try{if(typeof el.setSelectionRange==='function'&&el.value)el.setSelectionRange(el.value.length,el.value.length);}catch(e){}})();")
                  (egfx-browser--notify "Focused input [%s]" (upcase label)))
                 (widget
                  (egfx-browser--enter-widget-focus)
                  (egfx-browser-eval-js
                   "(function(){var el=window.__egfxFocusTarget;window.__egfxFocusTarget=null;if(!el)return;try{el.focus();}catch(e){}if(window.__egfxBridge&&window.__egfxBridge.syncState)window.__egfxBridge.syncState();})();")
                  (egfx-browser--notify "Focused control [%s]" (upcase label)))
                 (t
                  (egfx-browser--notify "Activated [%s]%s"
                                        (upcase label)
                                        (if (and (stringp text) (not (string-empty-p text)))
                                            (format ": %s" text)
                                          "")))))
               ('background
                (if (and (stringp href) (not (string-empty-p href)))
                    (progn
                      (egfx-browser--open-with-options
                       href :background t
                       :private egfx-browser--private
                       :profile-name egfx-browser--profile-name
                       :parent-buffer (current-buffer))
                      (egfx-browser--notify "Opened in background: %s" href))
                  (egfx-browser--notify "Hint [%s] has no target URL" (upcase label))))
               ('yank
                (let ((copied (if (and (stringp href) (not (string-empty-p href)))
                                  href
                                text)))
                  (if (and (stringp copied) (not (string-empty-p copied)))
                      (progn
                        (kill-new copied)
                        (egfx-browser--notify "Copied link: %s" copied))
                    (egfx-browser--notify "Hint [%s] has no URL to copy" (upcase label)))))
               ('code
                (let ((code (and (listp parsed) (plist-get parsed :code))))
                  (if (and (stringp code) (not (string-empty-p code)))
                      (let ((n (1+ (cl-count ?\n code))))
                        (kill-new code)
                        (egfx-browser--notify "Copied code block [%s]: %d line%s"
                                              (upcase label) n (if (= n 1) "" "s")))
                    (egfx-browser--notify "Hint [%s] has no code text" (upcase label)))))
               ((or 'table 'table-org 'element 'element-org)
                (let ((content (and (listp parsed) (plist-get parsed :content)))
                      (kind (or (and (listp parsed) (plist-get parsed :kind)) "element"))
                      (fmt (or (and (listp parsed) (plist-get parsed :format)) "markdown")))
                  (if (and (stringp content) (not (string-empty-p content)))
                      (let ((n (1+ (cl-count ?\n content))))
                        (kill-new content)
                        (egfx-browser--notify "Copied %s (%s) [%s]: %d line%s"
                                              kind (if (equal fmt "org") "Org" "Markdown")
                                              (upcase label) n (if (= n 1) "" "s")))
                    (egfx-browser--notify "Hint [%s] has no extractable content"
                                          (upcase label)))))))))))))

(defun egfx-browser--hints-step (buf char)
  "Append CHAR to the active hint prefix in BUF and filter or activate."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when egfx-browser--hints-state
        (let* ((st egfx-browser--hints-state)
               (mode (plist-get st :mode))
               (items (plist-get st :items))
               (pref (concat (or (plist-get st :prefix) "")
                             (downcase (char-to-string char))))
               (matches (cl-remove-if-not
                         (lambda (it)
                           (string-prefix-p pref (plist-get it :label)))
                         items)))
          (cond
           ((null matches)
            (message "No hint matching \"%s\"" (upcase pref)))
           ((and (= (length matches) 1)
                 (string= (plist-get (car matches) :label) pref))
            (egfx-browser--hints-activate-label pref mode))
           (t
            (plist-put st :prefix pref)
            (egfx-browser-eval-js
             (format "window.__egfxHints&&window.__egfxHints.filter(%s);"
                     (json-encode pref)))
            (message "Hint [%s]: %s (%d matches, DEL backspace, ESC cancel)"
                     mode (upcase pref) (length matches)))))))))

(defun egfx-browser--hints-backspace (buf)
  "Drop the last character of the active hint prefix in BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when egfx-browser--hints-state
        (let* ((st egfx-browser--hints-state)
               (mode (plist-get st :mode))
               (items (plist-get st :items))
               (pref (or (plist-get st :prefix) "")))
          (when (> (length pref) 0)
            (setq pref (substring pref 0 -1))
            (plist-put st :prefix pref)
            (egfx-browser-eval-js
             (format "window.__egfxHints&&window.__egfxHints.filter(%s);"
                     (json-encode pref)))
            (let ((cnt (length (cl-remove-if-not
                                (lambda (it)
                                  (string-prefix-p pref (plist-get it :label)))
                                items))))
              (message "Hint [%s]: %s (%d matches)"
                       mode (upcase pref) cnt))))))))

(defun egfx-browser--hints-confirm-first (buf)
  "Activate the first hint matching the current prefix in BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when egfx-browser--hints-state
        (let* ((st egfx-browser--hints-state)
               (mode (plist-get st :mode))
               (pref (or (plist-get st :prefix) ""))
               (items (plist-get st :items))
               (hit (cl-find-if
                     (lambda (it)
                       (string-prefix-p pref (plist-get it :label)))
                     items)))
          (if hit
              (egfx-browser--hints-activate-label (plist-get hit :label) mode)
            (egfx-browser--hints-clear-overlay buf)))))))

(defun egfx-browser--hints-install-map (buf alphabet)
  "Activate transient keymap capturing ALPHABET hint keys for BUF."
  (let ((map (make-sparse-keymap))
        (alpha-chars (string-to-list alphabet))
        (cancel-fn (lambda ()
                     (interactive)
                     (egfx-browser--hints-clear-overlay buf)
                     (egfx-browser--notify "Link hints canceled"))))
    ;; Catch non-alphabet printable letters/digits so a mistyped key (e.g. `q')
    ;; cancels hints safely instead of leaking through and closing the tab.
    (dolist (ch (append (number-sequence ?a ?z)
                        (number-sequence ?A ?Z)
                        (number-sequence ?0 ?9)))
      (unless (memq (downcase ch) alpha-chars)
        (define-key map (char-to-string ch) cancel-fn)))
    (dotimes (i (length alphabet))
      (let* ((ch (aref alphabet i))
             (lo (char-to-string ch))
             (hi (upcase lo))
             (fn (lambda ()
                   (interactive)
                   (egfx-browser--hints-step buf ch))))
        (define-key map lo fn)
        (define-key map hi fn)))
    (let ((bs-fn (lambda () (interactive) (egfx-browser--hints-backspace buf)))
          (ok-fn (lambda () (interactive) (egfx-browser--hints-confirm-first buf))))
      (define-key map (kbd "DEL") bs-fn)
      (define-key map (kbd "<backspace>") bs-fn)
      (define-key map (kbd "RET") ok-fn)
      (define-key map (kbd "<return>") ok-fn)
      (define-key map (kbd "<escape>") cancel-fn)
      (define-key map (kbd "C-g") cancel-fn)
      (when (eq egfx-browser-hints-on-scroll 'reposition)
        (define-key map (kbd "<down>") #'egfx-browser-scroll-down)
        (define-key map (kbd "<up>") #'egfx-browser-scroll-up)
        (define-key map (kbd "<next>") #'egfx-browser-scroll-page-down)
        (define-key map (kbd "<prior>") #'egfx-browser-scroll-page-up)
        (define-key map (kbd "SPC") #'egfx-browser-scroll-page-down)
        (define-key map (kbd "S-SPC") #'egfx-browser-scroll-page-up)))
    (with-current-buffer buf
      (setq egfx-browser--hints-exit-fn
            (set-transient-map
             map
             (lambda ()
               (and (buffer-live-p buf)
                    (eq (current-buffer) buf)
                    (not (null (buffer-local-value 'egfx-browser--hints-state buf)))))
             (lambda ()
               (when (and (buffer-live-p buf)
                          (buffer-local-value 'egfx-browser--hints-state buf))
                 (egfx-browser--hints-clear-overlay buf))))))))

(defconst egfx-browser--hints-need-engine "__egfx_need_engine__"
  "Value a hint script sent with a function prelude returns instead of items.
It means the page has no clip engine with `codeText' yet.")

(defun egfx-browser--hints-script (mode alphabet &optional prelude)
  "Return the JS that starts Link Hints for MODE with ALPHABET.
A non-empty PRELUDE string runs first in the same evaluation, inside a
`try', so one that throws still lets the collect script run; the collect
script stays last, so its value is still the items JSON.  A function
PRELUDE sends no source: when the page has no clip engine with `codeText',
the script returns `egfx-browser--hints-need-engine' instead of collecting."
  (let ((collect (egfx-browser--hints-collect-script mode alphabet)))
    (cond
     ((functionp prelude)
      (let ((fn-name (if (memq mode '(table table-org element element-org))
                         "elementText"
                       "codeText")))
        (format "if(window.__egfxClipEngine&&typeof window.__egfxClipEngine.%s==='function'){\n%s\n}else{%s}"
                fn-name collect (json-encode egfx-browser--hints-need-engine))))
     ((and (stringp prelude) (not (string-empty-p prelude)))
      (concat "try{\n" prelude "\n}catch(e){}\n" collect))
     (t collect))))

(defun egfx-browser--hints-start (mode &optional prelude)
  "Start an interactive Link Hints session for MODE.
MODE is `follow', `background', `yank', or `code'.  A non-empty PRELUDE
string is evaluated before the collect script, in the same evaluation.  A
function PRELUDE is called for that string only when the page answers that
it lacks the clip engine, and the session then starts again with it."
  (egfx-browser--ensure-buffer)
  (egfx-browser-focus-emacs)
  (let ((buf (current-buffer))
        (abc (egfx-browser--hints-alphabet)))
    (egfx-browser--hints-clear-overlay buf)
    (egfx-browser-eval-js
     (egfx-browser--hints-script mode abc prelude)
     (lambda (ok val)
       (when (and (buffer-live-p buf)
                  (or noninteractive (eq (window-buffer (selected-window)) buf)))
         (with-current-buffer buf
           (if (and ok (functionp prelude)
                    (equal val egfx-browser--hints-need-engine))
               (egfx-browser--hints-start mode (funcall prelude))
             (let ((items (and ok (stringp val) (not (string-empty-p val))
                               (ignore-errors
                                 (json-parse-string val
                                                    :object-type 'plist
                                                    :array-type 'list)))))
               (cond
                ((not ok)
                 (egfx-browser--notify "Link Hints failed on this page"))
                ((not (and (listp items) (> (length items) 0)))
                 (egfx-browser--notify (if (eq mode 'code)
                                           "No code blocks in viewport"
                                         "No clickable elements in viewport")))
                (t
                 (setq egfx-browser--hints-state
                       (list :mode mode :prefix "" :items items))
                 (egfx-browser--hints-install-map buf abc)
                 (message "Hint [%s]: type label (%d targets, ESC cancel)"
                          mode (length items))))))))))))

;; ---------------------------------------------------------------------------
;; Public Link Hints, Input Focus, Horizontal Scroll & Pagination Commands
;; ---------------------------------------------------------------------------

(defun egfx-browser-hint-follow ()
  "Show keyboard Link Hints to click links or focus inputs in the viewport."
  (interactive)
  (egfx-browser--hints-start 'follow))

(defun egfx-browser-hint-follow-background ()
  "Show keyboard Link Hints to open a link in a lazy background buffer."
  (interactive)
  (egfx-browser--hints-start 'background))

(defun egfx-browser-hint-yank ()
  "Show keyboard Link Hints to copy a target link's URL to the kill ring."
  (interactive)
  (egfx-browser--hints-start 'yank))

(defun egfx-browser-focus-input (&optional index)
  "Focus the primary visible text input (or 1-based INDEX) for typing."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((buf (current-buffer))
        (idx (if (numberp index) (max 1 (prefix-numeric-value index)) 1)))
    (egfx-browser-eval-js
     (format
      "(function(idx){
var vw=window.innerWidth||800,vh=window.innerHeight||600;
var sel='input:not([type=\"hidden\"]),textarea,[contenteditable=\"true\"],[contenteditable=\"\"]';
var raw=[],seen=new Set();
function walk(root,d){
  if(!root||d>5||raw.length>=300)return;
  var f;try{f=root.querySelectorAll(sel);}catch(e){f=[];}
  for(var i=0;i<f.length;i++){if(!seen.has(f[i])){seen.add(f[i]);raw.push(f[i]);}}
  var a;try{a=root.querySelectorAll('*');}catch(e){a=[];}
  for(var j=0;j<a.length;j++){if(a[j].shadowRoot)walk(a[j].shadowRoot,d+1);}
}
walk(document,0);
var out=[];
for(var i=0;i<raw.length;i++){
  var el=raw[i];
  if(el.disabled||el.readOnly)continue;
  if(el.tagName==='INPUT'){
    var ty=(el.type||'text').toLowerCase();
    if(ty==='button'||ty==='submit'||ty==='reset'||ty==='checkbox'||ty==='radio'||ty==='range'||ty==='file'||ty==='image'||ty==='color')continue;
  }
  var cs=window.getComputedStyle(el);
  if(!cs||cs.display==='none'||cs.visibility==='hidden'||parseFloat(cs.opacity)<0.05)continue;
  var r=el.getBoundingClientRect();
  if(r.width<12||r.height<8)continue;
  var vis=(r.bottom>0&&r.top<vh&&r.right>0&&r.left<vw)?1:0;
  var score=(vis?1000:0)+((el.type==='search'||el.getAttribute('role')==='searchbox')?200:0)+(el.autofocus?100:0)-Math.abs(r.top)*0.2;
  out.push({el:el,score:score,top:r.top,left:r.left});
}
if(!out.length)return JSON.stringify({found:false});
out.sort(function(a,b){return b.score-a.score;});
var pick=out[Math.min(out.length-1,Math.max(0,idx-1))].el;
try{pick.scrollIntoView({block:'center',inline:'nearest'});}catch(e){}
window.__egfxFocusTarget=pick;
return JSON.stringify({found:true,tag:pick.tagName.toLowerCase(),name:pick.name||pick.id||pick.placeholder||''});
})(%d);"
      idx)
     (lambda (ok val)
       (when (buffer-live-p buf)
         (with-current-buffer buf
           (let ((res (and ok (stringp val) (not (string-empty-p val))
                           (ignore-errors (json-parse-string val :object-type 'plist)))))
             (if (and (listp res) (eq (plist-get res :found) t))
                 (progn
                   (egfx-browser--enter-input-focus)
                   (egfx-browser-eval-js
                    "(function(){var el=window.__egfxFocusTarget;window.__egfxFocusTarget=null;if(!el)return;window.__egfxLastEditable=el;try{el.focus();}catch(e){}try{if(typeof el.setSelectionRange==='function'&&el.value)el.setSelectionRange(el.value.length,el.value.length);}catch(e){}})();")
                   (egfx-browser--notify "Focused %s%s (ESC to leave input)"
                                         (or (plist-get res :tag) "input")
                                         (let ((nm (plist-get res :name)))
                                           (if (and (stringp nm) (not (string-empty-p nm)))
                                               (format " (%s)" nm)
                                             ""))))
               (egfx-browser--notify "No visible editable input on page")))))))))

(defun egfx-browser--scroll-horizontally (dx)
  "Scroll the page, or the container the page script picks, by DX CSS pixels.
Ask the page which container to scroll, then aim a native wheel event at
it; fall back to a JavaScript scroll where that is unavailable."
  (if (not (egfx-browser--native-scroll-supported-p))
      (egfx-browser-eval-js
       (format "window.__egfxBridge?window.__egfxBridge.scroll(%d,0):window.scrollBy(%d,0);"
               dx dx))
    (let ((buf (current-buffer)))
      (egfx-browser-eval-js
       (format "(function(b){if(!b||!b.scrollPoint)return '';var p=b.scrollPoint(%d,0);return p?p[0]+','+p[1]:'center';})(window.__egfxBridge)"
               dx)
       (lambda (ok val)
         (when (buffer-live-p buf)
           (with-current-buffer buf
             (unless (and ok
                          (stringp val)
                          (cond
                           ((equal val "center") (egfx-browser--native-scroll dx 0))
                           ((string-match "\\`\\([-0-9.e]+\\),\\([-0-9.e]+\\)\\'" val)
                            (egfx-browser--native-scroll
                             dx 0 nil (cons (string-to-number (match-string 1 val))
                                            (string-to-number (match-string 2 val)))))))
               (egfx-browser-eval-js
                (format "window.__egfxBridge?window.__egfxBridge.scroll(%d,0):window.scrollBy(%d,0);"
                        dx dx))))))))))

(defun egfx-browser-scroll-left (&optional pixels)
  "Scroll the current web page or active container left by PIXELS.
Defaults to `egfx-browser-scroll-step'."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((dx (if (numberp pixels) (prefix-numeric-value pixels) egfx-browser-scroll-step)))
    (setq egfx-browser--scroll-x (max 0 (- (or egfx-browser--scroll-x 0) dx)))
    (egfx-browser--scroll-horizontally (- dx))))

(defun egfx-browser-scroll-right (&optional pixels)
  "Scroll the current web page or active container right by PIXELS.
Defaults to `egfx-browser-scroll-step'."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((dx (if (numberp pixels) (prefix-numeric-value pixels) egfx-browser-scroll-step)))
    (setq egfx-browser--scroll-x (max 0 (+ (or egfx-browser--scroll-x 0) dx)))
    (egfx-browser--scroll-horizontally dx)))

(defun egfx-browser-scroll-left-max ()
  "Scroll page or active horizontal container to the left edge (`z H')."
  (interactive)
  (egfx-browser--ensure-buffer)
  (setq egfx-browser--scroll-x 0)
  (egfx-browser-eval-js
   "window.__egfxBridge?window.__egfxBridge.scroll(0,0,'left'):window.scrollTo(0,window.scrollY||window.pageYOffset||0);"))

(defun egfx-browser-scroll-right-max ()
  "Scroll page or active horizontal container to the right edge (`z L')."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js
   "window.__egfxBridge?window.__egfxBridge.scroll(0,0,'right'):window.scrollTo(Math.max(0,Math.max(document.body?document.body.scrollWidth:0,document.documentElement?document.documentElement.scrollWidth:0)-(window.innerWidth||0)),window.scrollY||window.pageYOffset||0);"))

(defun egfx-browser--paginate (direction patterns)
  "Follow a pagination link for DIRECTION (`next' or `prev') matching PATTERNS."
  (egfx-browser--ensure-buffer)
  (let ((buf (current-buffer))
        (rel (if (eq direction 'next) "next" "prev"))
        (pats (vconcat (mapcar #'downcase patterns))))
    (egfx-browser-eval-js
     (format
      "(function(rel,pats){
var link=document.querySelector('link[rel=\"'+rel+'\"][href],a[rel=\"'+rel+'\"][href]');
if(link&&link.href){
  if(link.tagName==='A'){try{link.click();return JSON.stringify({found:true,url:link.href,via:'rel'});}catch(e){}}
  return JSON.stringify({found:true,url:link.href,navigate:true,via:'rel'});
}
var els=document.querySelectorAll('a[href],button,[role=\"button\"]');
var best=null,bestScore=-1;
for(var i=0;i<els.length;i++){
  var el=els[i];
  var cs=window.getComputedStyle(el);
  if(!cs||cs.display==='none'||cs.visibility==='hidden')continue;
  var r=el.getBoundingClientRect();
  if(r.width<4||r.height<4)continue;
  var txt=(el.innerText||el.getAttribute('aria-label')||el.title||'').trim().toLowerCase();
  if(!txt||txt.length>40)continue;
  for(var j=0;j<pats.length;j++){
    var p=pats[j],sc=-1;
    if(txt===p)sc=100;
    else if(p.length>=2&&(txt.indexOf(p)===0||txt.lastIndexOf(p)===txt.length-p.length))sc=70;
    else if(p.length>=3&&txt.indexOf(p)!==-1)sc=40;
    if(sc>0){
      sc+=Math.min(20,Math.max(0,r.top/200));
      if(sc>bestScore){bestScore=sc;best=el;}
    }
  }
}
if(!best)return JSON.stringify({found:false});
var u=best.href||'';
try{best.click();}catch(e){if(u)return JSON.stringify({found:true,url:u,navigate:true,via:'text'});}
return JSON.stringify({found:true,url:u,via:'text'});
})(%s,%s);"
      (json-encode rel)
      (json-encode pats))
     (lambda (ok val)
       (when (buffer-live-p buf)
         (with-current-buffer buf
           (let ((res (and ok (stringp val) (not (string-empty-p val))
                           (ignore-errors (json-parse-string val :object-type 'plist)))))
             (cond
              ((and (listp res) (eq (plist-get res :found) t))
               (when (and (eq (plist-get res :navigate) t)
                          (stringp (plist-get res :url))
                          (not (string-empty-p (plist-get res :url))))
                 (egfx-browser-goto (plist-get res :url)))
               (egfx-browser--notify "Followed %s page link" rel))
              (t
               (egfx-browser--notify "No %s page link found" rel))))))))))

(defun egfx-browser-next-page ()
  "Follow the next-page pagination link (`rel=\"next\"' or matching label)."
  (interactive)
  (egfx-browser--paginate 'next egfx-browser-next-page-patterns))

(defun egfx-browser-prev-page ()
  "Follow the previous-page pagination link (`rel=\"prev\"' or matching label)."
  (interactive)
  (egfx-browser--paginate 'prev egfx-browser-prev-page-patterns))

(provide 'egfx-browser-hints)
;;; egfx-browser-hints.el ends here
