// Offline Word/Token-Level Speech Recognition via `whisper-cli` (whisper.cpp Metal GPU)
// Adapted directly from `~/.pi/agent/shared/skills/speaking-drill/scripts/lib/{stt.mjs,metrics.mjs}`.

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const ZH_FILLERS = new Set(['嗯', '呃', '啊', '那个', '这个', '就是说', '然后呢']);
export const EN_FILLERS = new Set(['um', 'uh', 'erm', 'ah', 'hmm']);

const SPECIAL_TOKEN_RE = /^\[[_A-Z0-9]+\]$|^<\|.+\|>$/;
const PUNCT_ONLY_RE = /^[\s\p{P}\p{S}]+$/u;

export function discoverWhisperModel(homeDir = os.homedir()) {
  const candidates = [
    process.env.REEL_WHISPER_MODEL,
    path.join(homeDir, '.cache', 'pi-voice', 'models', 'ggml-large-v3-turbo-q5_0.bin'),
    path.join(homeDir, '.cache', 'pi-voice', 'models', 'ggml-large-v3-turbo.bin'),
    path.join(homeDir, '.cache', 'pi-voice', 'models', 'ggml-base.bin'),
    path.join(homeDir, '.cache', 'whisper', 'ggml-large-v3-turbo-q5_0.bin'),
    path.join(homeDir, '.cache', 'whisper', 'ggml-base.bin'),
  ].filter(Boolean);

  for (const c of candidates) {
    if (fs.existsSync(c) && fs.statSync(c).size > 1024 * 1024) {
      return c;
    }
  }
  const dirScan = [
    path.join(homeDir, '.cache', 'pi-voice', 'models'),
    path.join(homeDir, '.cache', 'whisper'),
  ];
  for (const d of dirScan) {
    if (!fs.existsSync(d)) continue;
    try {
      const hit = fs.readdirSync(d).find((f) => f.startsWith('ggml-') && f.endsWith('.bin'));
      if (hit) return path.join(d, hit);
    } catch { /* ignore */ }
  }
  return null;
}

function isFillerWord(raw) {
  const clean = String(raw || '')
    .trim()
    .toLowerCase()
    .replace(/^[\p{P}\s]+|[\p{P}\s]+$/gu, '');
  if (!clean) return false;
  return ZH_FILLERS.has(clean) || EN_FILLERS.has(clean);
}

/** Group raw whisper tokens/segments into crisp NLE subtitle phrases & filler spans. */
function normalizeClipSegments(rawTranscription, clipStartOut, clipEndOut, clipSpeed) {
  const phrases = [];
  const fillers = [];

  for (const seg of rawTranscription || []) {
    const segText = String(seg.text || '').trim();
    if (!segText || SPECIAL_TOKEN_RE.test(segText)) continue;

    const segFromSec = Number(seg.offsets?.from ?? 0) / 1000;
    const segToSec = Number(seg.offsets?.to ?? segFromSec * 1000 + 1500) / 1000;
    const rawTokens = Array.isArray(seg.tokens) ? seg.tokens : [];

    const words = [];
    for (const tok of rawTokens) {
      const tStr = String(tok.text ?? '');
      if (!tStr || SPECIAL_TOKEN_RE.test(tStr.trim())) continue;
      const fromSec = Number(tok.offsets?.from ?? segFromSec * 1000) / 1000;
      const toSec = Math.max(fromSec + 0.04, Number(tok.offsets?.to ?? fromSec * 1000 + 160) / 1000);
      const outFrom = Math.round((clipStartOut + fromSec / clipSpeed) * 100) / 100;
      const outTo = Math.round(Math.min(clipEndOut, clipStartOut + toSec / clipSpeed) * 100) / 100;
      if (outTo <= outFrom + 0.02) continue;
      const filler = !PUNCT_ONLY_RE.test(tStr) && isFillerWord(tStr);
      if (filler && outTo - outFrom >= 0.18) {
        fillers.push({
          start: outFrom,
          end: outTo,
          word: tStr.trim(),
        });
      }
      words.push({
        text: tStr,
        start: outFrom,
        end: outTo,
        p: typeof tok.p === 'number' ? Math.round(tok.p * 100) / 100 : null,
        filler,
      });
    }

    // Split long segments on sentence/clause punctuation or >24 visual units
    if (words.length > 0) {
      let bucket = [];
      let units = 0;
      const flushBucket = () => {
        if (!bucket.length) return;
        const txt = bucket
          .map((w) => w.text)
          .join('')
          .replace(/\s+([，。！？；：、,.!?;:])/g, '$1')
          .replace(/^[\s，。、,]+|[\s，。、,]+$/g, '')
          .trim();
        const s = bucket[0].start;
        const e = Math.max(s + 0.35, bucket[bucket.length - 1].end);
        if (txt && !PUNCT_ONLY_RE.test(txt) && e <= clipEndOut + 0.15) {
          phrases.push({
            start: Math.round(s * 100) / 100,
            end: Math.round(Math.min(clipEndOut, e) * 100) / 100,
            primary: txt,
            secondary: '',
            has_filler: bucket.some((w) => w.filler),
            words: bucket.filter((w) => !PUNCT_ONLY_RE.test(w.text)),
          });
        }
        bucket = [];
        units = 0;
      };

      for (const w of words) {
        bucket.push(w);
        for (const ch of w.text) {
          units += ch.charCodeAt(0) > 0x2e80 ? 1.0 : 0.48;
        }
        const endsClause = /[。！？；.!?;，,]$/.test(w.text.trim());
        const durSoFar = w.end - bucket[0].start;
        if ((endsClause && units >= 8) || units >= 23 || durSoFar >= 5.2) {
          flushBucket();
        }
      }
      flushBucket();
    } else {
      const outS = Math.round((clipStartOut + segFromSec / clipSpeed) * 100) / 100;
      const outE = Math.round(Math.min(clipEndOut, clipStartOut + segToSec / clipSpeed) * 100) / 100;
      const cleanSeg = segText.replace(/^[\s，。、,]+|[\s，。、,]+$/g, '').trim();
      if (cleanSeg && outE - outS >= 0.25) {
        phrases.push({
          start: outS,
          end: outE,
          primary: cleanSeg,
          secondary: '',
          has_filler: isFillerWord(cleanSeg),
          words: [],
        });
      }
    }
  }

  return { phrases, fillers };
}

export function createWhisperEngine({ cacheRoot, whisperCli, ffmpeg, runProc, ensureDir }) {
  async function transcribeClipSlice(videoFile, srcStart, srcEnd, lang = 'auto') {
    const model = discoverWhisperModel();
    if (!whisperCli || !model) {
      throw new Error(
        !whisperCli
          ? 'whisper-cli not found on PATH (brew install whisper-cpp)'
          : 'Local GGML model not found in ~/.cache/pi-voice/models/ or REEL_WHISPER_MODEL'
      );
    }
    const abs = path.resolve(videoFile);
    const st = fs.statSync(abs);
    const span = Math.max(0.4, srcEnd - srcStart);
    const key = crypto
      .createHash('sha1')
      .update(`asr:v1:${abs}:${st.size}:${srcStart.toFixed(2)}:${srcEnd.toFixed(2)}:${lang}:${path.basename(model)}`)
      .digest('hex')
      .slice(0, 18);
    const asrDir = ensureDir(path.join(cacheRoot, 'asr'));
    const cachedJson = path.join(asrDir, `${key}.json`);

    if (fs.existsSync(cachedJson)) {
      try {
        return { model: path.basename(model), cached: true, data: JSON.parse(fs.readFileSync(cachedJson, 'utf8')) };
      } catch { /* re-run */ }
    }

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'reel-asr-'));
    try {
      const wavFile = path.join(tmpDir, 'slice.wav');
      const outPrefix = path.join(tmpDir, 'whisper');
      const wavRes = await runProc(ffmpeg, [
        '-y', '-hide_banner', '-loglevel', 'error',
        '-ss', srcStart.toFixed(3),
        '-t', span.toFixed(3),
        '-i', abs,
        '-vn', '-ar', '16000', '-ac', '1', '-c:a', 'pcm_s16le',
        wavFile,
      ]);
      if (wavRes.code !== 0 || !fs.existsSync(wavFile)) {
        return { model: path.basename(model), cached: false, data: { transcription: [] } };
      }

      const threads = String(Math.max(2, Math.min(8, (os.cpus()?.length || 6) - 2)));
      const wRes = await runProc(whisperCli, [
        '-m', model,
        '-f', wavFile,
        '-l', lang || 'auto',
        '-ojf',
        '-of', outPrefix,
        '-np',
        '-t', threads,
      ]);
      const jsonOut = `${outPrefix}.json`;
      if (wRes.code !== 0 || !fs.existsSync(jsonOut)) {
        throw new Error(`whisper-cli failed (${wRes.code}): ${wRes.stderr.slice(-260)}`);
      }
      const parsed = JSON.parse(fs.readFileSync(jsonOut, 'utf8'));
      fs.writeFileSync(cachedJson, JSON.stringify(parsed), 'utf8');
      return { model: path.basename(model), cached: false, data: parsed };
    } finally {
      try {
        fs.rmSync(tmpDir, { recursive: true, force: true });
      } catch { /* ignore */ }
    }
  }

  async function transcribeTimeline(params = {}) {
    const lang = String(params.language || 'auto');
    const clips = Array.isArray(params.clips) && params.clips.length
      ? params.clips
      : params.source_file
        ? [{
            file: params.source_file,
            has_audio: true,
            src_start: 0,
            src_end: Number(params.out_duration || 15),
            start: 0,
            end: Number(params.out_duration || 15),
            speed: 1.0,
          }]
        : [];

    const allCaptions = [];
    const allFillers = [];
    let modelUsed = '';

    for (const c of clips) {
      if (c.muted || c.has_audio === false) continue;
      const cf = path.resolve(c.file || params.source_file || '');
      if (!cf || !fs.existsSync(cf)) continue;
      const ss = Math.max(0, Number(c.src_start ?? 0));
      const se = Math.max(ss + 0.3, Number(c.src_end ?? ss + 5));
      const cs = Math.max(0, Number(c.start ?? 0));
      const ce = Math.max(cs + 0.3, Number(c.end ?? cs + (se - ss)));
      const spd = Math.max(0.25, Number(c.speed || 1.0));

      const res = await transcribeClipSlice(cf, ss, se, lang);
      modelUsed = res.model;
      const { phrases, fillers } = normalizeClipSegments(
        res.data?.transcription || [],
        cs,
        ce,
        spd
      );
      allCaptions.push(...phrases);
      allFillers.push(...fillers);
    }

    // Ensure strictly monotonic non-overlapping caption timestamps
    allCaptions.sort((a, b) => a.start - b.start);
    for (let i = 0; i + 1 < allCaptions.length; i++) {
      if (allCaptions[i].end > allCaptions[i + 1].start) {
        allCaptions[i].end = Math.max(
          allCaptions[i].start + 0.2,
          Math.round((allCaptions[i + 1].start - 0.04) * 100) / 100
        );
      }
    }

    return {
      source: 'whisper-cli',
      model: modelUsed,
      count: allCaptions.length,
      captions: allCaptions,
      fillers: allFillers,
    };
  }

  return {
    available: () => Boolean(whisperCli && discoverWhisperModel()),
    modelPath: () => discoverWhisperModel(),
    transcribeTimeline,
  };
}
