// Built-in Studio `.cube` 3D LUT Generator + Real-Frame RGB Histogram & EBU R128 Loudness Scopes.

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { escapeFilterPath } from './av-frames.mjs';

function clamp01(v) {
  return Math.max(0.0, Math.min(1.0, v));
}

function sCurve(v, strength = 0.16) {
  const c = v - 0.5;
  return clamp01(v + strength * Math.sin(c * Math.PI * 2.0) * -0.5);
}

function writeCubeFile(outFile, title, size, transformFn) {
  if (fs.existsSync(outFile) && fs.statSync(outFile).size > 1024) return outFile;
  const lines = [
    `TITLE "${title}"`,
    `LUT_3D_SIZE ${size}`,
    'DOMAIN_MIN 0.0 0.0 0.0',
    'DOMAIN_MAX 1.0 1.0 1.0',
    '',
  ];
  const denom = size - 1;
  // Standard `.cube` order: Red fastest, then Green, then Blue
  for (let bi = 0; bi < size; bi++) {
    const b = bi / denom;
    for (let gi = 0; gi < size; gi++) {
      const g = gi / denom;
      for (let ri = 0; ri < size; ri++) {
        const r = ri / denom;
        const [or, og, ob] = transformFn(r, g, b);
        lines.push(`${clamp01(or).toFixed(6)} ${clamp01(og).toFixed(6)} ${clamp01(ob).toFixed(6)}`);
      }
    }
  }
  fs.writeFileSync(outFile, lines.join('\n') + '\n', 'utf8');
  return outFile;
}

export function ensureStudioLuts(cacheRoot, ensureDir) {
  const dir = ensureDir(path.join(cacheRoot, 'luts'));
  const size = 17;

  const kodak = writeCubeFile(
    path.join(dir, 'kodak-2383-print.cube'),
    'Reel Kodak 2383 Warm Print',
    size,
    (r, g, b) => {
      const luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      const rc = sCurve(r, 0.14) + luma * 0.028 - (1.0 - luma) * 0.012;
      const gc = sCurve(g, 0.13) + luma * 0.010;
      const bc = sCurve(b, 0.12) - luma * 0.024 + (1.0 - luma) * 0.022;
      return [rc, gc, bc];
    }
  );

  const crispCode = writeCubeFile(
    path.join(dir, 'crisp-code-rec709.cube'),
    'Reel Crisp Code & Terminal Rec709',
    size,
    (r, g, b) => {
      // Deepen dark UI chrome slightly while lifting syntax foreground clarity
      const lift = (v) => sCurve(v < 0.16 ? v * 0.92 : Math.min(1.0, v * 1.035), 0.11);
      return [lift(r), lift(g), lift(b)];
    }
  );

  const nordic = writeCubeFile(
    path.join(dir, 'nordic-slate.cube'),
    'Reel Nordic Documentary Slate',
    size,
    (r, g, b) => {
      const luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      const desat = (v) => luma + (v - luma) * 0.84;
      return [
        sCurve(desat(r) * 0.98, 0.10),
        sCurve(desat(g) * 1.00, 0.10),
        sCurve(desat(b) * 1.035, 0.10),
      ];
    }
  );

  return [
    { id: 'kodak-2383', title: 'Kodak 2383 胶片印片', file: kodak },
    { id: 'crisp-code', title: 'Crisp Code 终端高反差', file: crispCode },
    { id: 'nordic-slate', title: 'Nordic 冷调纪实岩灰', file: nordic },
  ];
}

export function createScopesEngine({ cacheRoot, ffmpeg, runProc, ensureDir }) {
  async function analyzeFrameRgb(videoOrImageFile, sec = 0, lutFile = '') {
    const abs = path.resolve(videoOrImageFile || '');
    if (!abs || !fs.existsSync(abs)) {
      return {
        r: new Array(32).fill(0.1),
        g: new Array(32).fill(0.1),
        b: new Array(32).fill(0.1),
        luma_avg: 0.5,
        highlight_clip_pct: 0,
      };
    }
    const isStill = /\.(jpg|jpeg|png|webp)$/i.test(abs);
    const vf = [];
    if (lutFile && fs.existsSync(path.resolve(lutFile)) && !isStill) {
      vf.push(`lut3d=file='${escapeFilterPath(path.resolve(lutFile))}'`);
    }
    vf.push('scale=160:90:flags=area', 'format=rgb24');

    const args = ['-hide_banner', '-loglevel', 'error'];
    if (!isStill) args.push('-ss', Math.max(0, Number(sec || 0)).toFixed(3));
    args.push('-i', abs, '-vf', vf.join(','), '-frames:v', '1', '-f', 'rawvideo', 'pipe:1');

    const res = await runProc(ffmpeg, args);
    const buf = res.stdout;
    if (res.code !== 0 || buf.length < 300) {
      return {
        r: new Array(32).fill(0.1),
        g: new Array(32).fill(0.1),
        b: new Array(32).fill(0.1),
        luma_avg: 0.5,
        highlight_clip_pct: 0,
      };
    }

    const rBins = new Float64Array(32);
    const gBins = new Float64Array(32);
    const bBins = new Float64Array(32);
    let sumLuma = 0;
    let clipped = 0;
    const nPx = Math.floor(buf.length / 3);

    for (let i = 0; i < nPx * 3; i += 3) {
      const rv = buf[i];
      const gv = buf[i + 1];
      const bv = buf[i + 2];
      rBins[rv >> 3]++;
      gBins[gv >> 3]++;
      bBins[bv >> 3]++;
      const y = 0.2126 * rv + 0.7152 * gv + 0.0722 * bv;
      sumLuma += y;
      if (rv >= 250 || gv >= 250 || bv >= 250) clipped++;
    }

    // Log-compressed normalization so shadow & midtone peaks both read clearly on GPU scope
    const norm = (arr) => {
      let peak = 1;
      const logArr = Array.from(arr, (v) => Math.log1p(v));
      for (const v of logArr) if (v > peak) peak = v;
      return logArr.map((v) => Math.round((v / peak) * 1000) / 1000);
    };

    return {
      r: norm(rBins),
      g: norm(gBins),
      b: norm(bBins),
      luma_avg: Math.round(((sumLuma / Math.max(1, nPx)) / 255) * 1000) / 10,
      highlight_clip_pct: Math.round((clipped / Math.max(1, nPx)) * 1000) / 10,
    };
  }

  async function analyzeAudioLoudness(videoFile, srcStart = 0, srcEnd = 15) {
    const abs = path.resolve(videoFile || '');
    if (!abs || !fs.existsSync(abs)) {
      return { integrated_lufs: -24.0, lra_lu: 6.0, true_peak_dbtp: -6.0, target_lufs: -16.0 };
    }
    const st = fs.statSync(abs);
    const s0 = Math.max(0, Number(srcStart || 0));
    const span = Math.max(0.5, Math.min(45.0, Number(srcEnd || s0 + 15) - s0));
    const key = crypto
      .createHash('sha1')
      .update(`lufs:${abs}:${st.size}:${s0.toFixed(1)}:${span.toFixed(1)}`)
      .digest('hex')
      .slice(0, 16);
    const dir = ensureDir(path.join(cacheRoot, 'scopes'));
    const cacheJson = path.join(dir, `${key}.json`);
    if (fs.existsSync(cacheJson)) {
      try {
        return JSON.parse(fs.readFileSync(cacheJson, 'utf8'));
      } catch { /* recompute */ }
    }

    const res = await runProc(ffmpeg, [
      '-hide_banner', '-nostats',
      '-ss', s0.toFixed(3),
      '-t', span.toFixed(3),
      '-i', abs,
      '-vn',
      '-af', 'ebur128=peak=true',
      '-f', 'null',
      '-',
    ]);
    const txt = res.stderr || '';
    const allI = Array.from(txt.matchAll(/I:\s*(-?\d+(?:\.\d+)?)\s*LUFS/g));
    const allLra = Array.from(txt.matchAll(/LRA:\s*(\d+(?:\.\d+)?)\s*LU/g));
    const allTp = Array.from(txt.matchAll(/Peak:\s*(-?\d+(?:\.\d+)?)\s*dBFS/g));
    const mI = allI.length ? allI[allI.length - 1] : null;
    const mLra = allLra.length ? allLra[allLra.length - 1] : null;
    const mTp = allTp.length ? allTp[allTp.length - 1] : null;
    const out = {
      integrated_lufs: mI ? Number(mI[1]) : -36.0,
      lra_lu: mLra ? Number(mLra[1]) : 0.0,
      true_peak_dbtp: mTp ? Number(mTp[1]) : -36.0,
      target_lufs: -16.0,
    };
    fs.writeFileSync(cacheJson, JSON.stringify(out), 'utf8');
    return out;
  }

  async function analyzeScopes(params = {}) {
    const luts = ensureStudioLuts(cacheRoot, ensureDir);
    const frameTarget = params.frame_file && fs.existsSync(path.resolve(params.frame_file))
      ? path.resolve(params.frame_file)
      : params.file || '';
    const [rgb, loudness] = await Promise.all([
      analyzeFrameRgb(frameTarget, params.sec || 0, params.lut_file || ''),
      params.has_audio === false
        ? Promise.resolve({ integrated_lufs: -70.0, lra_lu: 0.0, true_peak_dbtp: -70.0, target_lufs: -16.0 })
        : analyzeAudioLoudness(params.file || '', params.src_start || 0, params.src_end || 15),
    ]);
    return { rgb, loudness, builtin_luts: luts };
  }

  return { analyzeScopes, ensureStudioLuts: () => ensureStudioLuts(cacheRoot, ensureDir) };
}
