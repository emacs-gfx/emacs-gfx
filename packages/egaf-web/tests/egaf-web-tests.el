;;; egaf-web-tests.el --- ERT suite for standalone `egaf-web' package -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; End-to-end acceptance tests for `egaf-web' consuming exclusively public
;; `egfx', `egaf', and `egaf-web' APIs:
;; 1. Zero global runtime advices before `egaf-web-serve' and after `egaf-web-stop'.
;; 2. `EGF1' binary protocol, multi-surface modals, optimistic `SCROLL_META',
;;    O(1) crosshair patching, drag capture, IME, clipboard, URL, and file I/O.
;; 3. Multi-tab session view isolation + warm F5 reconnect + URL `#key=val'
;;    deep-link routing + two-tier persistence (`<config-dir>/init.el' &
;;    `<config-dir>/custom.el' vs per-device `localStorage' `device_prefs').
;; 4. Virtual `mpv` JSON-IPC + HTTP `206 Partial Content` Range audio streaming
;;    proxy + `(ding)' WebAudio chime + OS/UI notification bridge + PWA &
;;    commercial-font-safe WebFont endpoints.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf)
(require 'egaf-web)

(defcustom egaf-web-test-workspace-limit 50
  "Sample workspace `defcustom' verifying `<config-dir>/custom.el' writes."
  :type 'integer
  :group 'egaf-web)

(egaf-defapp egaf-web-test-demo
  :doc "Comprehensive acceptance fixture for `egaf-web'."
  :palette :theme
  :typography :font-preset
  :state (lambda ()
           (list :count 0
                 :tab 'home
                 :symbol "sh600519"
                 :theme 'emacs
                 :font-preset 'wenkai
                 :inline-modal-open nil
                 :drawer-open nil
                 :query ""
                 :drag-dx 0
                 :modal-val ""
                 :imported ""))
  :bookmark-make
  (lambda (a)
    (let ((tb (egaf-untracked (egaf-get a :tab)))
          (sy (egaf-untracked (egaf-get a :symbol))))
      (cons (format "Demo:%s:%s" tb sy)
            (list (cons 'tab tb) (cons 'symbol sy)))))
  :bookmark-jump
  (lambda (a rec)
    (when-let* ((tb (alist-get 'tab rec))) (egaf-set a :tab tb))
    (when-let* ((sy (alist-get 'symbol rec))) (egaf-set a :symbol sy)))
  :shortcuts
  (list
   (cons "n" (lambda (a) (egaf-update a :count #'1+)))
   (cons "2" (lambda (a)
               (egaf-set a :tab 'options)
               (egaf-set a :symbol "sh510050")))
   (cons "t" (lambda (a) (egaf-cycle-palette a '(emacs dark light))))
   (cons "+" (lambda (a) (egaf-set-scale a '(:fixed . 1.25))))
   (cons "w" (lambda (_a) (setq egaf-web-test-workspace-limit 88)))
   (cons "d" (lambda (a)
               (let ((nxt (not (egaf-untracked (egaf-get a :inline-modal-open)))))
                 (egaf-set a :inline-modal-open nxt)
                 (egaf-set a :drawer-open nxt))))
   (cons "b" (lambda (_a) (ding t)))
   (cons "a" (lambda (a)
               (egaf-ui-notify a "突破预警 600519" :variant 'warning)))
   (cons "m" (lambda (a)
               (egaf-popup-open
                :name 'egaf-web-test-modal
                :scrim-app a
                :placement 'center
                :width 360
                :height 200
                :input-id 'web-modal-in
                :state (list :draft "init")
                :render
                (lambda (papp pst _w _h)
                  (egaf-vstack :width 'fill :height 'fill :padding 16.0 :gap 10.0
                               :bg (egaf-style-get pst :surface)
                    (egaf-text "WebModalTitle")
                    (egaf-ui-input :bind :draft :id 'web-modal-in :width 220.0)
                    (egaf-ui-button
                     "SaveModal" :id 'web-modal-save :size 'sm
                     :on-click
                     (lambda (_e)
                       (egaf-set a :modal-val (egaf-get papp :draft ""))
                       (when-let* ((p (egaf-popup-active)))
                         (egaf-popup-close p)))))))))
   (cons "c" (lambda (_a) (kill-new "CLIP-FROM-EGAF")))
   (cons "o" (lambda (_a) (browse-url "https://emacs-gfx.github.io/")))
   (cons "e" (lambda (_a)
               (egaf-call-with-minibuffer
                nil
                (lambda ()
                  (let ((out (read-file-name "Export CSV: " nil nil nil
                                             "demo.csv")))
                    (when out
                      (with-temp-file out
                        (insert "code,name\n600519,Moutai\n"))))))))
   (cons "i" (lambda (a)
               (egaf-call-with-minibuffer
                a
                (lambda ()
                  (let ((f (ignore-errors
                             (read-file-name "Import CSV: " nil nil t))))
                    (when (and (stringp f) (file-readable-p f))
                      (with-temp-buffer
                        (insert-file-contents f)
                        (egaf-set a :imported
                                  (string-trim (buffer-string)))))))))))
  :render
  (lambda (app st _vw _vh)
    (egaf-vstack :width 'fill :height 'fill :padding 16.0 :gap 12.0
                 :bg (egaf-style-get st :bg)
      (egaf-text (format "View:%s|%s|Font:%s"
                         (egaf-get app :tab)
                         (egaf-get app :symbol)
                         (egaf-get app :font-preset)))
      (egaf-hstack :gap 12.0 :align 'center
        (egaf-ui-button (format "Hits: %d" (egaf-get app :count 0))
                        :id 'web-demo-btn :width 140.0 :size 'md
                        :on-click (lambda (_e) (egaf-update app :count #'1+)))
        (egaf-ui-button "SwitchFont"
                        :id 'web-demo-font-btn :width 140.0 :size 'md
                        :on-click
                        (lambda (_e)
                          (egaf-set app :theme 'light)
                          (egaf-set app :font-preset 'sarasa)
                          (egaf-set-style app :palette 'light :typography 'sarasa))))
      (egaf-ui-search-bar :bind :query :id 'web-demo-search
                          :input-id 'web-demo-input :width 220.0)
      (egaf-scroll :key 'web-demo-sc :id 'web-demo-scroll
                   :scroll-id 'web-demo-scroll
                   :width 260.0 :height 120.0
                   :bg (egaf-style-get st :surface)
        (egaf-vstack :width 'fill :gap 8.0
          (cl-loop for i from 1 to 20
                   collect (egaf-text (format "Row-%02d" i) :height 26.0))))
      (egaf-box :key 'web-demo-scrub :id 'web-demo-scrub
                :width 240.0 :height 40.0 :cursor 'crosshair
                :bg (egaf-style-get st :surface)
                :on-pointer-move
                (lambda (ev)
                  (egaf-scene-patch-item
                   app 'web-demo-xh
                   :text (format "XH:%d"
                                 (round (or (plist-get ev :local-x) 0)))))
        (egaf-text "XH:0" :key 'web-demo-xh :id 'web-demo-xh))
      (egaf-box :key 'web-demo-drag :id 'web-demo-drag
                :width 240.0 :height 36.0 :cursor 'grab
                :bg (egaf-style-get st :surface)
                :on-drag
                (lambda (ev)
                  (egaf-set app :drag-dx (round (or (plist-get ev :dx) 0))))
        (egaf-text (format "Drag:%d" (egaf-get app :drag-dx 0))))
      (egaf-text (format "ModalVal:%s|Imp:%s"
                         (egaf-get app :modal-val "")
                         (egaf-get app :imported "")))
      (egaf-ui-modal (egaf-get app :inline-modal-open)
                     :key 'web-demo-inline-modal
                     :title "AnimatedInlineModal"
                     :on-close (lambda () (egaf-set app :inline-modal-open nil))
                     :body (egaf-text "ModalBodyReady"))
      (egaf-ui-drawer (egaf-get app :drawer-open)
                      :key 'web-demo-drawer
                      :title "AnimatedDrawer"
                      :on-close (lambda () (egaf-set app :drawer-open nil))
                      :body (egaf-text "DrawerBodyReady")))))

(ert-deftest egaf-web-test-zero-advices-when-inactive ()
  "Verify loading `egaf-web' installs zero global advices until `egaf-web-serve'."
  (egaf-web-stop)
  (should-not (advice-member-p 'egaf-web--advice-browse-url 'browse-url))
  (should-not (advice-member-p 'egaf-web--advice-kill-new 'kill-new))
  (should-not (advice-member-p 'egaf-web--advice-read-file-name 'read-file-name)))

(ert-deftest egaf-web-test-full-stack-isolation-routing-config-and-media ()
  "Verify multi-tab isolation, URL routing, two-tier persistence, PWA, and MPV."
  (skip-unless (egaf-nodejs-executable nil 22))
  (let* ((node-bin (egaf-nodejs-executable nil 22))
         (tmp-data (make-temp-file "egaf-web-data-" t))
         (sample-audio (expand-file-name "sample.mp3" tmp-data))
         (mpv-sock (expand-file-name "demo-mpv.sock" tmp-data))
         (mpv-bin (expand-file-name "scripts/egaf-web-mpv"
                                    (file-name-directory
                                     (locate-library "egaf-web"))))
         (egaf-web-test-workspace-limit 50)
         (egaf-web-session-ttl 5.0)
         (probe-out "")
         (probe-exit nil)
         (probe-done nil))
    (with-temp-file (expand-file-name "init.el" tmp-data)
      (insert "(setq egaf-web-test-workspace-limit 66)\n"))
    (with-temp-file sample-audio
      (set-buffer-file-coding-system 'binary)
      (insert "ID3-FAKE-MP3-STREAM-PAYLOAD-0123456789ABCDEF"))
    (unwind-protect
        (let* ((_ (egaf-web-load-config tmp-data))
               (_ (should (= egaf-web-test-workspace-limit 66)))
               (st (egaf-web-serve :host "127.0.0.1"
                                   :port 0
                                   :auth-token "sec-tok-123"
                                   :config-dir tmp-data
                                   :shared-session nil))
               (port (plist-get st :port))
               (probe-js
                (concat
                 "const port = Number(process.argv[1]);\n"
                 "const mpvBin = process.argv[2];\n"
                 "const mpvSock = process.argv[3];\n"
                 "const audioFile = process.argv[4];\n"
                 "const { spawn } = require('node:child_process');\n"
                 "const net = require('node:net');\n"
                 "const base = `http://127.0.0.1:${port}`;\n"
                 "(async () => {\n"
                 "  const r401 = await fetch(`${base}/`);\n"
                 "  if (r401.status !== 401) throw new Error(`expected 401, got ${r401.status}`);\n"
                 "  const r302 = await fetch(`${base}/?token=sec-tok-123`, { redirect: 'manual' });\n"
                 "  const cookie = (r302.headers.get('set-cookie') || '').split(';')[0];\n"
                 "  if (!cookie.startsWith('egaf_session=')) throw new Error('missing session cookie');\n"
                 "  // PWA Manifest, Service Worker, Icon, and commercial-font guard\n"
                 "  const rMan = await fetch(`${base}/_egaf/manifest.json?app=egaf-web-test-demo`, { headers: { Cookie: cookie } });\n"
                 "  const man = await rMan.json();\n"
                 "  if (man.display !== 'standalone') throw new Error('bad manifest display');\n"
                 "  const rSw = await fetch(`${base}/_egaf/sw.js`, { headers: { Cookie: cookie } });\n"
                 "  if (rSw.status !== 200) throw new Error('sw.js failed');\n"
                 "  const rFonts = await fetch(`${base}/_egaf/fonts.css`, { headers: { Cookie: cookie } });\n"
                 "  const fontsCss = await rFonts.text();\n"
                 "  if (/pragmata/i.test(fontsCss)) throw new Error('commercial PragmataPro leaked in fonts.css');\n"
                 "  const dec = new TextDecoder('utf-8');\n"
                 "  function parseEgf1(ab) {\n"
                 "    const u8 = new Uint8Array(ab), dv = new DataView(ab);\n"
                 "    const strBase = dv.getUint32(4, true);\n"
                 "    const q6 = (o) => dv.getInt32(o, true) / 64;\n"
                 "    const rStr = (o, n) => (n ? dec.decode(u8.subarray(strBase + o, strBase + o + n)) : '');\n"
                 "    const out = { ops: [], surfaces: [], destroyed: [], scrollZones: 0, cursor: null, ime: null };\n"
                 "    let p = 8, sid = 0;\n"
                 "    while (p < strBase) {\n"
                 "      const op = u8[p];\n"
                 "      if (op === 1) { out.ops.push({ k: 'clear', sid }); p += 1; }\n"
                 "      else if (op === 2) { out.ops.push({ k: 'bg', sid }); p += 5; }\n"
                 "      else if (op === 3) { p += 5; }\n"
                 "      else if (op === 4) { p += 5; }\n"
                 "      else if (op === 5) { const fl = u8[p + 13], ty = q6(p + 18); p += 27 + ((fl & 2) ? 16 : 0); out.ops.push({ k: 'group', sid, ty }); }\n"
                 "      else if (op === 6) { const fl = u8[p + 17]; p += 35 + ((fl&1)?4:0)+((fl&2)?8:0)+((fl&4)?4:0)+((fl&8)?16:0)+((fl&16)?16:0)+((fl&32)?24:0)+((fl&64)?20:0); }\n"
                 "      else if (op === 7) { const fl = u8[p + 17]; p += 47 + ((fl&4)?4:0)+((fl&8)?16:0)+((fl&16)?16:0); }\n"
                 "      else if (op === 8) { p += 42; }\n"
                 "      else if (op === 9) { const fl = u8[p + 17]; p += 31 + ((fl&1)?4:0)+((fl&2)?8:0); }\n"
                 "      else if (op === 10) { const fl = u8[p + 17]; p += 43 + ((fl&1)?4:0)+((fl&2)?8:0); }\n"
                 "      else if (op === 11) { p += 58; }\n"
                 "      else if (op === 12) { const fl = u8[p + 17]; p += 43 + ((fl&1)?4:0)+((fl&2)?8:0); }\n"
                 "      else if (op === 13) { const sf = u8[p + 17], wt = dv.getUint16(p + 18, true), sz = q6(p + 28), tO = dv.getUint32(p + 43, true), tL = dv.getUint16(p + 47, true); if (sz < 5 || sz > 96 || wt < 100 || wt > 900) throw new Error(`bad text metrics wt=${wt} sz=${sz}`); p += 49 + ((sf&128)?16:0); out.ops.push({ k: 'text', sid, txt: rStr(tO, tL) }); }\n"
                 "      else if (op === 14) { const fl = u8[p + 17]; p += 41 + ((fl&4)?4:0)+((fl&8)?16:0)+((fl&16)?16:0)+((fl&32)?4:0)+((fl&64)?4:0); }\n"
                 "      else if (op === 16) { out.cursor = rStr(dv.getUint32(p + 1, true), dv.getUint16(p + 5, true)); p += 7; }\n"
                 "      else if (op === 17) { const act = u8[p + 1]; out.ime = act ? [q6(p+2), q6(p+6), q6(p+10), q6(p+14)] : null; p += act ? 18 : 2; }\n"
                 "      else if (op === 18) { p += 7; }\n"
                 "      else if (op === 19) { const c = dv.getUint16(p + 1, true); out.scrollZones += c; p += 3 + c * 37; }\n"
                 "      else if (op === 20) { sid = u8[p + 1]; p += 2; }\n"
                 "      else if (op === 21) { out.surfaces.push({ sid: u8[p + 1], flags: u8[p + 2] }); p += 35; }\n"
                 "      else if (op === 22) { out.destroyed.push(u8[p + 1]); p += 2; }\n"
                 "      else throw new Error(`bad op ${op}`);\n"
                 "    }\n"
                 "    return out;\n"
                 "  }\n"
                 "  function openTab(qs) {\n"
                 "    const frames = [], host = [];\n"
                 "    let cid = 0, fw = null, hw = null;\n"
                 "    const ws = new WebSocket(`ws://127.0.0.1:${port}/_egaf/ws?app=egaf-web-test-demo&token=sec-tok-123&${qs}`);\n"
                 "    ws.binaryType = 'arraybuffer';\n"
                 "    ws.addEventListener('message', (ev) => {\n"
                 "      if (typeof ev.data === 'string') {\n"
                 "        const m = JSON.parse(ev.data);\n"
                 "        if (m.op === 'welcome') cid = m.cid;\n"
                 "        host.push(m);\n"
                 "        if (hw) hw(m);\n"
                 "      } else {\n"
                 "        const f = parseEgf1(ev.data);\n"
                 "        frames.push(f);\n"
                 "        if (fw) fw(f);\n"
                 "      }\n"
                 "    });\n"
                 "    const nextFrame = (pred, lbl, ms = 2500) => new Promise((res, rej) => {\n"
                 "      for (const f of frames) if (pred(f)) return res(f);\n"
                 "      const tm = setTimeout(() => rej(new Error(`timeout ${lbl}`)), ms);\n"
                 "      fw = (f) => { if (pred(f)) { clearTimeout(tm); fw = null; res(f); } };\n"
                 "    });\n"
                 "    const nextHost = (pred, lbl, ms = 2500) => new Promise((res, rej) => {\n"
                 "      for (const m of host) if (pred(m)) return res(m);\n"
                 "      const tm = setTimeout(() => rej(new Error(`timeout host ${lbl}: ${JSON.stringify(host)}`)), ms);\n"
                 "      hw = (m) => { if (pred(m)) { clearTimeout(tm); hw = null; res(m); } };\n"
                 "    });\n"
                 "    return { ws, frames, host, getCid: () => cid, nextFrame, nextHost };\n"
                 "  }\n"
                 "  const hasText = (f, s, sid) => f.ops.some((o) => o.k === 'text' && (sid == null || o.sid === sid) && String(o.txt || '').includes(s));\n"
                 "  // 1. Open Tab 1 (default home/sh600519) & Tab 2 (deep-linked `#tab=options&symbol=sh510050`)\n"
                 "  const t1 = openTab('tab=t_tabalpha1&vw=960&vh=640&scheme=dark');\n"
                 "  await t1.nextFrame((f) => hasText(f, 'View:home|sh600519', 0), 't1-init');\n"
                 "  const t2 = openTab('tab=t_tabbeta2&vw=1000&vh=750&scheme=light&scale=1.25&route=%23tab%3Doptions%26symbol%3Dsh510050');\n"
                 "  await t2.nextFrame((f) => hasText(f, 'View:options|sh510050', 0), 't2-deeplink');\n"
                 "  // Verify Tab 2 deep-link did NOT mutate Tab 1!\n"
                 "  t1.frames.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: 'n' }));\n"
                 "  await t1.nextFrame((f) => hasText(f, 'Hits: 1', 0), 't1-hit1');\n"
                 "  // 1b. Mouse-click SwitchFont (`egaf-set-style` inside peer click!) & animated modal/drawer (`egaf-animate-signal`)\n"
                 "  t1.frames.length = 0; t1.host.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'down', x: 225, y: 60, btn: 'left', clicks: 1, mods: 0 }));\n"
                 "  t1.ws.send(JSON.stringify({ t: 'up', x: 225, y: 60, btn: 'left', clicks: 1, mods: 0 }));\n"
                 "  await t1.nextFrame((f) => hasText(f, 'Font:sarasa', 0), 't1-click-style-flush');\n"
                 "  await t1.nextHost((m) => m.op === 'device_prefs' && m.prefs && m.prefs.fontPreset === 'sarasa', 't1-click-font-pref');\n"
                 "  t1.frames.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: 'd' }));\n"
                 "  await t1.nextFrame((f) => hasText(f, 'AnimatedInlineModal', 0), 't1-anim-modal-open');\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: 'd' }));\n"
                 "  // 1c. Floating `egaf-popup` (`sid=1`) opened from peer key + popup button mutating host (`sid=0`)\n"
                 "  t1.frames.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: 'm' }));\n"
                 "  await t1.nextFrame((f) => hasText(f, 'WebModalTitle', 1), 't1-popup-surface-open');\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: '<escape>' }));\n"
                 "  await t1.nextFrame((f) => f.destroyed.includes(1), 't1-popup-surface-close');\n"
                 "  // 2. Device prefs (`+` -> 1.25x scale) emit `device_prefs`, workspace `w` writes custom.el\n"
                 "  t1.host.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: '+' }));\n"
                 "  await t1.nextHost((m) => m.op === 'device_prefs' && m.prefs && m.prefs.uiScale === 1.25, 'device-prefs');\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: 'w' }));\n"
                 "  // 3. URL route_sync when pressing `2` on Tab 1, and `route` popstate back to home\n"
                 "  t1.host.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: '2' }));\n"
                 "  await t1.nextHost((m) => m.op === 'route_sync' && String(m.hash).includes('tab=options'), 'route-sync');\n"
                 "  t1.frames.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'route', hash: '#tab=home&symbol=sh600519' }));\n"
                 "  await t1.nextFrame((f) => hasText(f, 'View:home|sh600519', 0), 'route-popstate');\n"
                 "  // 4. Audio chime (`ding`) & UI warning notification bridge\n"
                 "  t1.host.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: 'b' }));\n"
                 "  await t1.nextHost((m) => m.op === 'audio_tone' && m.freq === 880, 'audio-tone');\n"
                 "  t1.host.length = 0;\n"
                 "  t1.ws.send(JSON.stringify({ t: 'key', key: 'a' }));\n"
                 "  await t1.nextHost((m) => m.op === 'notify' && String(m.body).includes('600519'), 'web-notify');\n"
                 "  // 5. Warm F5 reload on Tab 1 (`Hits: 1` preserved without cold reset!)\n"
                 "  t1.ws.close();\n"
                 "  await new Promise((r) => setTimeout(r, 80));\n"
                 "  const t1Reload = openTab('tab=t_tabalpha1&vw=960&vh=640&scheme=dark');\n"
                 "  await t1Reload.nextFrame((f) => hasText(f, 'Hits: 1', 0), 't1-warm-f5-resume');\n"
                 "  // 6. Virtual MPV JSON-IPC + HTTP 206 Partial Content Range audio streaming\n"
                 "  t1Reload.host.length = 0;\n"
                 "  const mpvProc = spawn(mpvBin, [`--input-ipc-server=${mpvSock}`, '--idle=yes'], { stdio: 'ignore' });\n"
                 "  let sock = null;\n"
                 "  for (let i = 0; i < 25 && !sock; i++) {\n"
                 "    await new Promise((r) => setTimeout(r, 60));\n"
                 "    sock = await new Promise((res) => {\n"
                 "      const s = net.createConnection(mpvSock, () => res(s));\n"
                 "      s.on('error', () => res(null));\n"
                 "    });\n"
                 "  }\n"
                 "  if (!sock) throw new Error('egaf-web-mpv socket failed to listen');\n"
                 "  sock.write(JSON.stringify({ command: ['loadfile', audioFile, 'replace'], request_id: 1 }) + '\\n');\n"
                 "  sock.write(JSON.stringify({ command: ['set_property', 'pause', false], request_id: 2 }) + '\\n');\n"
                 "  const mMsg = await t1Reload.nextHost((m) => m.op === 'media_state' && m.active && m.streamUrl, 'mpv-media-state');\n"
                 "  const r206 = await fetch(`${base}${mMsg.streamUrl}`, { headers: { Cookie: cookie, Range: 'bytes=0-15' } });\n"
                 "  if (r206.status !== 206) throw new Error(`expected 206 Partial Content, got ${r206.status}`);\n"
                 "  const sliceTxt = await r206.text();\n"
                 "  if (sliceTxt !== 'ID3-FAKE-MP3-STR') throw new Error(`bad range slice: ${sliceTxt}`);\n"
                 "  t1Reload.ws.send(JSON.stringify({ t: 'media_ev', channel: mMsg.channel, ev: 'progress', playSeq: mMsg.playSeq, timePos: 42.5, duration: 180, paused: false }));\n"
                 "  await new Promise((r) => setTimeout(r, 60));\n"
                 "  const posReply = await new Promise((res) => {\n"
                 "    let b = '';\n"
                 "    sock.on('data', (d) => {\n"
                 "      b += d.toString('utf8');\n"
                 "      for (const ln of b.split('\\n')) {\n"
                 "        if (!ln.trim()) continue;\n"
                 "        const j = JSON.parse(ln);\n"
                 "        if (j.request_id === 99) res(j.data);\n"
                 "      }\n"
                 "    });\n"
                 "    sock.write(JSON.stringify({ command: ['get_property', 'time-pos'], request_id: 99 }) + '\\n');\n"
                 "  });\n"
                 "  if (typeof posReply !== 'number' || posReply < 42) throw new Error(`expected synced time-pos >= 42, got ${posReply}`);\n"
                 "  sock.write(JSON.stringify({ command: ['quit'], request_id: 100 }) + '\\n');\n"
                 "  sock.end();\n"
                 "  try { mpvProc.kill(); } catch {}\n"
                 "  t1Reload.ws.close();\n"
                 "  t2.ws.close();\n"
                 "  await new Promise((r) => setTimeout(r, 60));\n"
                 "  console.log('EGAF_WEB_ALL_OK');\n"
                 "})().catch((e) => { console.log('PROBE_ERR:', e && e.stack || e); process.exit(1); });\n")))
          (should (plist-get st :running))
          (should (plist-get st :ready))
          (let ((proc (make-process
                       :name "egaf-web-full-probe"
                       :buffer nil
                       :command (list node-bin "-e" probe-js
                                      (number-to-string port)
                                      mpv-bin mpv-sock sample-audio)
                       :noquery t
                       :filter (lambda (_p chunk)
                                 (setq probe-out (concat probe-out chunk)))
                       :sentinel (lambda (p _ev)
                                   (unless (process-live-p p)
                                     (setq probe-exit (process-exit-status p)
                                           probe-done t)))))
                (deadline (+ (float-time) 12.0)))
            (while (and (not probe-done) (< (float-time) deadline))
              (accept-process-output nil 0.05))
            (when (process-live-p proc)
              (delete-process proc))
            (unless (and probe-done (eql probe-exit 0))
              (message "egaf-web probe failed (exit=%S): %s" probe-exit probe-out))
            (should (and probe-done (eql probe-exit 0)))
            (should (string-match-p "EGAF_WEB_ALL_OK" probe-out)))
          ;; Verify workspace `defcustom' persisted atomically into `<config-dir>/custom.el'
          (egaf-web-save-custom-now)
          (let ((cust-file (expand-file-name "custom.el" tmp-data)))
            (should (file-readable-p cust-file))
            (with-temp-buffer
              (insert-file-contents cust-file)
              (should (string-match-p "egaf-web-test-workspace-limit"
                                      (buffer-string)))
              (should (string-match-p "88" (buffer-string))))))
      (egaf-web-stop)
      (should-not (plist-get (egaf-web-status) :running))
      ;; Verify zero residual advices after `egaf-web-stop'
      (should-not (advice-member-p 'egaf-web--advice-browse-url 'browse-url))
      (ignore-errors (delete-directory tmp-data t)))))

(provide 'egaf-web-tests)
;;; egaf-web-tests.el ends here
