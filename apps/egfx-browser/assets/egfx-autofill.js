/* egfx-autofill.js --- Secure login form detector, React/Vue autofill & 2-step capture
   SPDX-License-Identifier: GPL-3.0-or-later */
(function () {
  "use strict";
  if (window.__egfxAutofill && window.__egfxAutofill.version === 1) {
    window.__egfxAutofill.arm();
    return;
  }

  var STEP1_KEY = "__egfx_step1_user__";
  var STEP1_TTL_MS = 180000;
  var USER_RE = /(^|[^a-z])(user|uname|username|login|email|mail|account|acct|phone|mobile|member|uid)([^a-z]|$)/i;
  var OTP_RE = /(^|[^a-z])(otp|totp|2fa|mfa|passcode|authcode|verif|code)([^a-z]|$)|验证码|动态码|安全码/i;
  var SEARCH_RE = /(^|[^a-z])(search|query|keyword|filter|find)([^a-z]|$)|搜索|查找/i;
  var SUBMIT_TEXT_RE = /^(sign\s*in|log\s*in|login|submit|continue|next|verify|confirm|register|sign\s*up|create\s*account|登录|登入|下一步|继续|提交|注册|确认|验证)$/i;

  var armed = false;
  var lastFilledSig = "";
  var lastSubmittedSig = "";
  var lastSubmittedAt = 0;
  var lastFormReportSig = "";
  var mutTm = 0;

  function isTopFrame() {
    try {
      return window.self === window.top;
    } catch (e) {
      return false;
    }
  }

  function bridgeSend(msg) {
    try {
      if (window.__egfxBridge && typeof window.__egfxBridge.send === "function") {
        return window.__egfxBridge.send(msg);
      }
    } catch (e) {}
    return false;
  }

  function deepActiveElement() {
    var cur = document.activeElement;
    for (var d = 0; cur && cur.shadowRoot && cur.shadowRoot.activeElement && d < 12; d++) {
      cur = cur.shadowRoot.activeElement;
    }
    return cur;
  }

  function isVisibleSafeInput(el) {
    if (!el || el.nodeType !== 1 || el.disabled || el.readOnly) return false;
    if ((el.tagName || "").toUpperCase() !== "INPUT") return false;
    if (el.getAttribute("aria-hidden") === "true" || el.hasAttribute("hidden")) return false;
    var cs;
    try {
      cs = window.getComputedStyle(el);
    } catch (e) {
      return false;
    }
    if (!cs || cs.display === "none" || cs.visibility === "hidden" || cs.visibility === "collapse") {
      return false;
    }
    if (parseFloat(cs.opacity || "1") < 0.05) return false;
    var r = el.getBoundingClientRect();
    if (r.width < 12 || r.height < 10) return false;
    if (r.right <= 0 || r.bottom <= 0) return false;
    if (r.left >= (window.innerWidth || 4096) + 200) return false;
    return true;
  }

  function collectInputs(root, out, depth) {
    if (!root || depth > 8 || out.length >= 160) return;
    var nodes;
    try {
      nodes = root.querySelectorAll("input");
    } catch (e) {
      nodes = [];
    }
    for (var i = 0; i < nodes.length && out.length < 160; i++) {
      if (isVisibleSafeInput(nodes[i])) out.push(nodes[i]);
    }
    var all;
    try {
      all = root.querySelectorAll("*");
    } catch (e2) {
      all = [];
    }
    for (var j = 0; j < all.length && out.length < 160; j++) {
      if (all[j].shadowRoot) collectInputs(all[j].shadowRoot, out, depth + 1);
    }
  }

  function attrText(el) {
    return [
      el.name || "",
      el.id || "",
      el.getAttribute("autocomplete") || "",
      el.getAttribute("placeholder") || "",
      el.getAttribute("aria-label") || ""
    ].join(" ");
  }

  function isOtpInput(el) {
    var tp = (el.type || "text").toLowerCase();
    if (tp === "password" || tp === "hidden" || tp === "checkbox" || tp === "radio" || tp === "submit" || tp === "button" || tp === "file") {
      return false;
    }
    var ac = (el.getAttribute("autocomplete") || "").toLowerCase();
    if (ac.indexOf("one-time-code") >= 0) return true;
    var meta = attrText(el);
    if (!OTP_RE.test(meta)) return false;
    var ml = el.maxLength;
    var im = (el.inputMode || "").toLowerCase();
    return (ml > 0 && ml <= 10) || im === "numeric" || tp === "number" || tp === "tel" || tp === "text";
  }

  function isUsernameCandidate(el) {
    var tp = (el.type || "text").toLowerCase();
    if (tp !== "text" && tp !== "email" && tp !== "tel" && tp !== "url") return false;
    if (isOtpInput(el)) return false;
    var ac = (el.getAttribute("autocomplete") || "").toLowerCase();
    if (ac.indexOf("username") >= 0 || ac === "email") return true;
    var meta = attrText(el);
    if (SEARCH_RE.test(meta) && !USER_RE.test(meta)) return false;
    return tp === "email" || tp === "tel" || USER_RE.test(meta);
  }

  function scopeContainerOf(el) {
    if (!el) return document;
    if (el.form) return el.form;
    var cur = el.parentElement;
    for (var d = 0; cur && d < 6 && cur !== document.body && cur !== document.documentElement; d++) {
      var cnt = 0;
      try {
        cnt = cur.querySelectorAll("input").length;
      } catch (e) {}
      if (cnt >= 2 && cnt <= 16) return cur;
      cur = cur.parentElement;
    }
    return document;
  }

  function analyzeFields(preferEl) {
    var inputs = [];
    collectInputs(document, inputs, 0);
    var active = preferEl && isVisibleSafeInput(preferEl) ? preferEl : deepActiveElement();
    if (!isVisibleSafeInput(active)) active = null;

    var pwInputs = [];
    var newPwInputs = [];
    var otpInputs = [];
    var userInputs = [];

    for (var i = 0; i < inputs.length; i++) {
      var el = inputs[i];
      var tp = (el.type || "text").toLowerCase();
      var ac = (el.getAttribute("autocomplete") || "").toLowerCase();
      if (tp === "password") {
        pwInputs.push(el);
        if (ac.indexOf("new-password") >= 0) newPwInputs.push(el);
      } else if (isOtpInput(el)) {
        otpInputs.push(el);
      } else if (isUsernameCandidate(el)) {
        userInputs.push(el);
      }
    }

    if (newPwInputs.length === 0 && pwInputs.length >= 2) {
      var sameScope = scopeContainerOf(pwInputs[0]) === scopeContainerOf(pwInputs[1]);
      if (sameScope) newPwInputs = pwInputs.slice(0, 2);
    }

    var primaryPw = null;
    if (active && (active.type || "").toLowerCase() === "password") {
      primaryPw = active;
    } else if (pwInputs.length > 0) {
      primaryPw = pwInputs[0];
    }

    var scope = primaryPw ? scopeContainerOf(primaryPw) : (active ? scopeContainerOf(active) : document);
    var chosenUser = null;
    if (active && isUsernameCandidate(active)) {
      chosenUser = active;
    }
    if (!chosenUser && primaryPw) {
      var pwIdx = inputs.indexOf(primaryPw);
      for (var k = pwIdx - 1; k >= 0; k--) {
        var cand = inputs[k];
        var ctp = (cand.type || "text").toLowerCase();
        if ((ctp === "text" || ctp === "email" || ctp === "tel") && !isOtpInput(cand)) {
          if (scope === document || (scope.contains && scope.contains(cand))) {
            if (!SEARCH_RE.test(attrText(cand)) || isUsernameCandidate(cand)) {
              chosenUser = cand;
              break;
            }
          }
        }
      }
    }
    if (!chosenUser && userInputs.length > 0) {
      for (var u = 0; u < userInputs.length; u++) {
        if (scope === document || (scope.contains && scope.contains(userInputs[u]))) {
          chosenUser = userInputs[u];
          break;
        }
      }
      if (!chosenUser) chosenUser = userInputs[0];
    }

    var chosenOtp = null;
    if (active && isOtpInput(active)) {
      chosenOtp = active;
    } else if (otpInputs.length > 0) {
      chosenOtp = otpInputs[0];
    }

    var focusedKind = "none";
    if (active) {
      if ((active.type || "").toLowerCase() === "password") {
        focusedKind = newPwInputs.indexOf(active) >= 0 ? "new-password" : "password";
      } else if (isOtpInput(active)) {
        focusedKind = "otp";
      } else if (active === chosenUser || isUsernameCandidate(active)) {
        focusedKind = "username";
      }
    }

    return {
      inputs: inputs,
      userEl: chosenUser,
      pwEl: primaryPw,
      allPw: pwInputs,
      newPw: newPwInputs,
      otpEl: chosenOtp,
      focusedKind: focusedKind
    };
  }

  function setControlledValue(el, val) {
    if (!el || typeof val !== "string") return false;
    try {
      var prev = String(el.value || "");
      try {
        el.focus({ preventScroll: true });
      } catch (ef) {
        try { el.focus(); } catch (ef2) {}
      }
      var proto = window.HTMLInputElement && window.HTMLInputElement.prototype;
      var desc = proto && Object.getOwnPropertyDescriptor(proto, "value");
      if (desc && desc.set) {
        desc.set.call(el, val);
      } else {
        el.value = val;
      }
      if (el._valueTracker && typeof el._valueTracker.setValue === "function") {
        el._valueTracker.setValue(prev);
      }
      var evIn;
      try {
        evIn = new InputEvent("input", { bubbles: true, composed: true, inputType: "insertReplacementText", data: val });
      } catch (ei) {
        evIn = new Event("input", { bubbles: true });
      }
      el.dispatchEvent(evIn);
      el.dispatchEvent(new Event("change", { bubbles: true }));
      return true;
    } catch (e) {
      return false;
    }
  }

  function saveStep1Username(username) {
    var clean = String(username || "").trim();
    if (!clean || clean.length > 256) return;
    try {
      window.sessionStorage.setItem(
        STEP1_KEY,
        JSON.stringify({ u: clean, o: window.location.origin, t: Date.now() })
      );
    } catch (e) {}
  }

  function consumeStep1Username() {
    try {
      var raw = window.sessionStorage.getItem(STEP1_KEY);
      if (!raw) return "";
      var obj = JSON.parse(raw);
      if (!obj || obj.o !== window.location.origin) return "";
      if (Date.now() - Number(obj.t || 0) > STEP1_TTL_MS) {
        window.sessionStorage.removeItem(STEP1_KEY);
        return "";
      }
      return String(obj.u || "").trim();
    } catch (e) {
      return "";
    }
  }

  function clearStep1Username() {
    try {
      window.sessionStorage.removeItem(STEP1_KEY);
    } catch (e) {}
  }

  function probe() {
    if (!isTopFrame()) {
      return { ok: false, reason: "iframe", isTopFrame: false };
    }
    var st = analyzeFields(null);
    return {
      ok: true,
      origin: window.location.origin,
      isTopFrame: true,
      hasUsername: !!st.userEl,
      hasPassword: st.allPw.length > 0,
      hasNewPassword: st.newPw.length > 0,
      hasOtp: !!st.otpEl,
      focusedKind: st.focusedKind
    };
  }

  function emitFormStateIfChanged() {
    if (!isTopFrame()) return;
    var p = probe();
    if (!p.ok) return;
    var sig = [p.origin, p.hasUsername ? 1 : 0, p.hasPassword ? 1 : 0, p.hasNewPassword ? 1 : 0, p.hasOtp ? 1 : 0].join(":");
    if (sig === lastFormReportSig) return;
    lastFormReportSig = sig;
    if (p.hasPassword || p.hasNewPassword || p.hasOtp || p.hasUsername) {
      bridgeSend("egfx:auth-form:" + JSON.stringify(p));
    }
  }

  function fill(opts) {
    if (!isTopFrame()) {
      return { ok: false, reason: "iframe" };
    }
    var cfg = opts || {};
    if (cfg.expectedOrigin && window.location.origin !== cfg.expectedOrigin) {
      return {
        ok: false,
        reason: "origin-mismatch",
        pageOrigin: window.location.origin,
        expectedOrigin: cfg.expectedOrigin
      };
    }

    var st = analyzeFields(null);
    var filledUser = false;
    var filledPw = false;
    var filledOtp = false;
    var count = 0;

    if (cfg.onlyGenerated) {
      var targets = st.newPw.length > 0 ? st.newPw : (st.pwEl ? [st.pwEl] : []);
      for (var i = 0; i < targets.length; i++) {
        if (setControlledValue(targets[i], String(cfg.password || ""))) {
          filledPw = true;
          count++;
        }
      }
      lastFilledSig = "";
      return {
        ok: count > 0,
        reason: count > 0 ? "" : "no-password-field",
        origin: window.location.origin,
        filledUsername: false,
        filledPassword: filledPw,
        filledOtp: false,
        filledCount: count
      };
    }

    if (st.userEl && cfg.username && String(cfg.username).length > 0) {
      if (setControlledValue(st.userEl, String(cfg.username))) {
        filledUser = true;
        count++;
        saveStep1Username(cfg.username);
      }
    }

    if (st.pwEl && cfg.password && String(cfg.password).length > 0) {
      if (setControlledValue(st.pwEl, String(cfg.password))) {
        filledPw = true;
        count++;
      }
    }

    if (st.otpEl && cfg.totp && String(cfg.totp).length > 0) {
      if (setControlledValue(st.otpEl, String(cfg.totp))) {
        filledOtp = true;
        count++;
      }
    }

    if (filledPw) {
      var effUser = st.userEl ? String(st.userEl.value || "").trim() : String(cfg.username || "").trim();
      lastFilledSig = window.location.origin + "\0" + effUser + "\0" + String(cfg.password);
    }

    return {
      ok: count > 0,
      reason: count > 0 ? "" : "no-matching-field",
      origin: window.location.origin,
      filledUsername: filledUser,
      filledPassword: filledPw,
      filledOtp: filledOtp,
      filledCount: count
    };
  }

  function maybeCaptureCredentialSubmission(hintEl) {
    if (!isTopFrame()) return;
    var st = analyzeFields(hintEl || null);

    if (st.allPw.length === 0) {
      if (st.userEl) {
        var uval = String(st.userEl.value || "").trim();
        if (uval) saveStep1Username(uval);
      }
      return;
    }

    var pwVal = "";
    if (st.newPw.length > 0 && st.newPw[0].value) {
      pwVal = String(st.newPw[0].value);
    } else if (st.pwEl && st.pwEl.value) {
      pwVal = String(st.pwEl.value);
    } else {
      for (var i = 0; i < st.allPw.length; i++) {
        if (st.allPw[i].value) {
          pwVal = String(st.allPw[i].value);
          break;
        }
      }
    }
    if (!pwVal) return;

    var userVal = st.userEl ? String(st.userEl.value || "").trim() : "";
    if (!userVal) {
      userVal = consumeStep1Username();
    }

    var sig = window.location.origin + "\0" + userVal + "\0" + pwVal;
    if (sig === lastFilledSig) {
      clearStep1Username();
      return;
    }
    var now = Date.now();
    if (sig === lastSubmittedSig && now - lastSubmittedAt < 1500) {
      return;
    }
    lastSubmittedSig = sig;
    lastSubmittedAt = now;

    bridgeSend(
      "egfx:pw-submit:" +
        JSON.stringify({
          origin: window.location.origin,
          url: window.location.href,
          username: userVal,
          password: pwVal,
          isRegistration: st.newPw.length >= 2
        })
    );
  }

  function looksLikeSubmitTrigger(target) {
    if (!target || target.nodeType !== 1) return false;
    var btn = target.closest
      ? target.closest("button,input[type='submit'],input[type='button'],[role='button'],a")
      : null;
    if (!btn) return false;
    var tag = (btn.tagName || "").toUpperCase();
    var tp = (btn.type || "").toLowerCase();
    if (tp === "submit") return true;
    if (tag === "BUTTON" && (!btn.getAttribute("type") || tp === "submit")) return true;
    var label = ((btn.value || "") + " " + (btn.textContent || "") + " " + (btn.getAttribute("aria-label") || ""))
      .replace(/\s+/g, " ")
      .trim();
    return SUBMIT_TEXT_RE.test(label);
  }

  function arm() {
    if (!isTopFrame()) return { ok: false, reason: "iframe" };
    if (!armed) {
      armed = true;
      document.addEventListener(
        "submit",
        function (e) {
          var firstIn = e && e.target && e.target.querySelector ? e.target.querySelector("input[type='password'],input") : null;
          maybeCaptureCredentialSubmission(firstIn);
        },
        true
      );
      document.addEventListener(
        "keydown",
        function (e) {
          if (e && e.key === "Enter" && !e.isComposing) {
            var act = deepActiveElement();
            if (act && (act.tagName || "").toUpperCase() === "INPUT") {
              maybeCaptureCredentialSubmission(act);
            }
          }
        },
        true
      );
      document.addEventListener(
        "click",
        function (e) {
          if (e && looksLikeSubmitTrigger(e.target)) {
            maybeCaptureCredentialSubmission(null);
          }
        },
        true
      );
      document.addEventListener(
        "focusin",
        function (e) {
          var t = e && e.target;
          if (t && (t.tagName || "").toUpperCase() === "INPUT") {
            emitFormStateIfChanged();
          }
        },
        true
      );
      if (typeof MutationObserver === "function" && document.documentElement) {
        var obs = new MutationObserver(function () {
          if (mutTm) return;
          mutTm = setTimeout(function () {
            mutTm = 0;
            emitFormStateIfChanged();
          }, 350);
        });
        obs.observe(document.documentElement, { childList: true, subtree: true });
      }
    }
    emitFormStateIfChanged();
    return probe();
  }

  window.__egfxAutofill = {
    version: 1,
    arm: arm,
    probe: probe,
    fill: fill
  };
})();
