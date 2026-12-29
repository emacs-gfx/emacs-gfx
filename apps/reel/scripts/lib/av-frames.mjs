// Persistent Hardware VideoToolbox Frame Server (`AVAssetImageGenerator`) + `.cube` LUT Preview.
// Zero npm dependencies; compiles cached Swift daemon once on macOS and falls back to FFmpeg elsewhere.

import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { createInterface } from 'node:readline';

const SWIFT_AV_DAEMON_SRC = `
import AVFoundation
import AppKit
import Foundation

struct Req: Decodable {
  let id: Int
  let file: String
  let sec: Double
  let width: Int
  let exact: Bool
  let out: String
}

struct Resp: Encodable {
  let id: Int
  let ok: Bool
  let file: String?
  let sec: Double?
  let error: String?
}

final class GeneratorPool {
  private var order: [String] = []
  private var map: [String: AVAssetImageGenerator] = [:]
  private let limit = 8

  func generator(for path: String) -> AVAssetImageGenerator {
    if let existing = map[path] {
      if let idx = order.firstIndex(of: path) {
        order.remove(at: idx)
        order.append(path)
      }
      return existing
    }
    let url = URL(fileURLWithPath: path)
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    if order.count >= limit, let oldest = order.first {
      order.removeFirst()
      map.removeValue(forKey: oldest)
    }
    order.append(path)
    map[path] = gen
    return gen
  }
}

let pool = GeneratorPool()
let encoder = JSONEncoder()
let decoder = JSONDecoder()

while let line = readLine() {
  let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
  if trimmed.isEmpty { continue }
  guard let data = trimmed.data(using: .utf8),
        let req = try? decoder.decode(Req.self, from: data) else {
    continue
  }
  do {
    let gen = pool.generator(for: req.file)
    let maxDim = CGFloat(max(320, min(2560, req.width)))
    gen.maximumSize = CGSize(width: maxDim, height: maxDim)
    if req.exact {
      gen.requestedTimeToleranceBefore = .zero
      gen.requestedTimeToleranceAfter = .zero
    } else {
      let tol = CMTime(seconds: 0.06, preferredTimescale: 600)
      gen.requestedTimeToleranceBefore = tol
      gen.requestedTimeToleranceAfter = tol
    }
    let target = CMTime(seconds: max(0.0, req.sec), preferredTimescale: 600)
    var actual = CMTime.zero
    let cgImg = try gen.copyCGImage(at: target, actualTime: &actual)
    let rep = NSBitmapImageRep(cgImage: cgImg)
    guard let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.88]) else {
      throw NSError(domain: "ReelAV", code: 2, userInfo: [NSLocalizedDescriptionKey: "JPEG encode failed"])
    }
    try jpg.write(to: URL(fileURLWithPath: req.out), options: .atomic)
    let outData = try encoder.encode(Resp(id: req.id, ok: true, file: req.out, sec: CMTimeGetSeconds(actual), error: nil))
    if let s = String(data: outData, encoding: .utf8) {
      print(s)
      fflush(stdout)
    }
  } catch {
    if let outData = try? encoder.encode(Resp(id: req.id, ok: false, file: nil, sec: nil, error: error.localizedDescription)),
       let s = String(data: outData, encoding: .utf8) {
      print(s)
      fflush(stdout)
    }
  }
}
`;

export function escapeFilterPath(filePath) {
  return String(filePath || '')
    .replace(/\\/g, '\\\\')
    .replace(/:/g, '\\:')
    .replace(/'/g, "\\'")
    .replace(/\[/g, '\\[')
    .replace(/\]/g, '\\]');
}

export function createFrameEngine({ cacheRoot, swiftc, ffmpeg, childEnv, runProc, ensureDir }) {
  let daemonChecked = false;
  let daemonBin = null;
  let daemonProc = null;
  let reqSeq = 0;
  const pending = new Map();

  async function ensureDaemonBin() {
    if (daemonChecked) return daemonBin;
    daemonChecked = true;
    if (!swiftc) return null;
    const binDir = ensureDir(path.join(cacheRoot, 'bin'));
    const hash = crypto.createHash('sha1').update(SWIFT_AV_DAEMON_SRC).digest('hex').slice(0, 10);
    const outBin = path.join(binDir, `av-frame-daemon-${hash}`);
    if (fs.existsSync(outBin)) {
      daemonBin = outBin;
      return outBin;
    }
    const srcFile = path.join(binDir, `av-frame-daemon-${hash}.swift`);
    fs.writeFileSync(srcFile, SWIFT_AV_DAEMON_SRC, 'utf8');
    const res = await runProc(swiftc, ['-O', srcFile, '-o', outBin]);
    if (res.code === 0 && fs.existsSync(outBin)) {
      daemonBin = outBin;
      return outBin;
    }
    return null;
  }

  async function getDaemon() {
    if (daemonProc && daemonProc.exitCode === null && !daemonProc.killed) {
      return daemonProc;
    }
    const bin = await ensureDaemonBin();
    if (!bin) return null;
    const child = spawn(bin, [], {
      env: childEnv,
      stdio: ['pipe', 'pipe', 'ignore'],
    });
    const rl = createInterface({ input: child.stdout, crlfDelay: Infinity });
    rl.on('line', (line) => {
      let msg;
      try {
        msg = JSON.parse(line);
      } catch {
        return;
      }
      if (msg && pending.has(msg.id)) {
        const fn = pending.get(msg.id);
        pending.delete(msg.id);
        fn(msg);
      }
    });
    const failAll = () => {
      for (const [, fn] of pending) fn({ ok: false, error: 'daemon_closed' });
      pending.clear();
      if (daemonProc === child) daemonProc = null;
    };
    child.on('close', failAll);
    child.on('error', failAll);
    daemonProc = child;
    return child;
  }

  function pruneFrameCache(dir, maxFiles = 240) {
    try {
      const entries = fs
        .readdirSync(dir)
        .filter((f) => f.startsWith('ef_') && f.endsWith('.jpg'))
        .map((f) => {
          const full = path.join(dir, f);
          return { full, mtime: fs.statSync(full).mtimeMs };
        });
      if (entries.length <= maxFiles) return;
      entries.sort((a, b) => a.mtime - b.mtime);
      const drop = entries.length - maxFiles;
      for (let i = 0; i < drop; i++) {
        try {
          fs.unlinkSync(entries[i].full);
        } catch { /* ignore */ }
      }
    } catch { /* ignore */ }
  }

  let decodeCount = 0;

  async function decodeFrame(params = {}) {
    const absFile = path.resolve(params.file || '');
    if (!fs.existsSync(absFile)) {
      throw new Error(`Media file missing: ${absFile}`);
    }
    const stat = fs.statSync(absFile);
    const exact = params.exact !== false;
    const sec = Math.max(0, Number(params.sec || 0));
    const bucketMs = exact ? Math.round(sec * 60) * 16 : Math.round(sec * 16) * 62;
    const targetSec = bucketMs / 1000;
    const w = Math.max(480, Math.min(1920, Number(params.width || (exact ? 1280 : 768))));
    const lutFile = params.lut_file && fs.existsSync(path.resolve(params.lut_file))
      ? path.resolve(params.lut_file)
      : '';
    const lutTag = lutFile ? `${lutFile}:${fs.statSync(lutFile).mtimeMs}` : '';

    const key = crypto
      .createHash('sha1')
      .update(`${absFile}:${stat.size}:${bucketMs}:${w}:${exact ? 'e' : 's'}:${lutTag}`)
      .digest('hex')
      .slice(0, 18);
    const outDir = ensureDir(path.join(cacheRoot, 'exact-frames'));
    const outJpg = path.join(outDir, `ef_${key}.jpg`);

    if (fs.existsSync(outJpg)) {
      return { file: outJpg, sec: targetSec, source_file: absFile, backend: 'cache' };
    }

    decodeCount++;
    if (decodeCount % 40 === 0) pruneFrameCache(outDir, 240);

    // Fast path: persistent macOS AVAssetImageGenerator hardware VideoToolbox daemon (when no 3D LUT)
    if (!lutFile) {
      const proc = await getDaemon();
      if (proc) {
        const id = ++reqSeq;
        const daemonRes = await new Promise((resolve) => {
          const tm = setTimeout(() => {
            pending.delete(id);
            resolve({ ok: false, error: 'timeout' });
          }, 2500);
          pending.set(id, (val) => {
            clearTimeout(tm);
            resolve(val);
          });
          try {
            proc.stdin.write(
              JSON.stringify({ id, file: absFile, sec: targetSec, width: w, exact, out: outJpg }) + '\n'
            );
          } catch (err) {
            clearTimeout(tm);
            pending.delete(id);
            resolve({ ok: false, error: err.message });
          }
        });
        if (daemonRes && daemonRes.ok && fs.existsSync(outJpg)) {
          return {
            file: outJpg,
            sec: Number(daemonRes.sec ?? targetSec),
            source_file: absFile,
            backend: 'avfoundation-vt',
          };
        }
      }
    }

    // Universal FFmpeg path (also renders real-time `.cube` 3D LUT preview!)
    const vfParts = [];
    if (lutFile) {
      vfParts.push(`lut3d=file='${escapeFilterPath(lutFile)}'`);
    }
    vfParts.push(`scale=${w}:-2`);

    const r = await runProc(ffmpeg, [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-ss', targetSec.toFixed(3),
      '-i', absFile,
      '-vf', vfParts.join(','),
      '-frames:v', '1',
      '-q:v', exact ? '2' : '4',
      outJpg,
    ]);
    if (r.code !== 0 || !fs.existsSync(outJpg)) {
      throw new Error(`Frame decode failed: ${r.stderr.slice(0, 220)}`);
    }
    return { file: outJpg, sec: targetSec, source_file: absFile, backend: lutFile ? 'ffmpeg-lut3d' : 'ffmpeg' };
  }

  function stop() {
    if (daemonProc && !daemonProc.killed) {
      try {
        daemonProc.kill('SIGTERM');
      } catch { /* ignore */ }
    }
    daemonProc = null;
  }

  return { decodeFrame, stop };
}
