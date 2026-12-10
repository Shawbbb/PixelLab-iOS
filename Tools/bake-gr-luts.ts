// Bakes GR Color Engine (fspseva/gr-color-engine, PolyForm Noncommercial 1.0.0,
// "GR Color Engine by callmeSeva" https://callmeseva.cc/recipelab) image controls
// into 33^3 RGB float32 LUTs. Per-pixel stages of FRAGMENT_SRC are ported 1:1;
// spatial stages (clarity, sharpness, vignette, grain) are left to the app.
import { writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { buildUniforms } from '/tmp/grsrc/gr-color-engine/packages/engine/src/engine/uniforms';
import { packChain, CURVE_SAMPLES } from '/tmp/grsrc/gr-color-engine/packages/engine/src/engine/ops';
import { IMAGE_CONTROLS, createDefaultParams } from '/tmp/grsrc/gr-color-engine/packages/engine/src/recipes';

const N = 33;
const out = process.argv[2];
mkdirSync(out, { recursive: true });

type V = [number, number, number];
const clamp = (x: number, a = 0, b = 1) => Math.min(b, Math.max(a, x));
const toLin = (c: V): V => c.map((v) => Math.pow(Math.max(v, 0), 2.2)) as V;
const toSrgb = (c: V): V => c.map((v) => Math.pow(Math.max(v, 0), 1 / 2.2)) as V;
const luma = (c: V) => 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
const smooth = (e0: number, e1: number, x: number) => { const t = clamp((x - e0) / (e1 - e0)); return t * t * (3 - 2 * t); };
const scurve = (x: number, k: number) => clamp(x + k * (x - 0.5) * (1 - Math.abs(2 * x - 1)));

function curveAt(tab: Float32Array, ch: number, x: number) {
  // shader: table indexed by gamma-encoded input, quantised to 16 bit
  const t = Math.pow(clamp(x), 1 / 2.2) * 1023;
  const i0 = Math.floor(Math.min(t, 1022)); const f = t - i0;
  const q = (v: number) => Math.round(clamp(v) * 65535) / 65535;
  return q(tab[ch * CURVE_SAMPLES + i0]) * (1 - f) + q(tab[ch * CURVE_SAMPLES + i0 + 1]) * f;
}
function hueRotate(c: V, deg: number): V {
  const r = deg * Math.PI / 180, cs = Math.cos(r), sn = Math.sin(r), k = 0.57735;
  const d = k * (c[0] + c[1] + c[2]);
  const cross: V = [k * (c[2] - c[1]), k * (c[0] - c[2]), k * (c[1] - c[0])];
  return [0, 1, 2].map((i) => c[i] * cs + cross[i] * sn + k * d * (1 - cs)) as V;
}
function rgb2hsl(c: V): V {
  const mx = Math.max(...c), mn = Math.min(...c), l = (mx + mn) / 2, d = mx - mn;
  const s = d < 1e-5 ? 0 : d / Math.max(1 - Math.abs(2 * l - 1), 1e-5);
  let h = 0;
  if (d > 1e-5) {
    if (mx === c[0]) h = (((c[1] - c[2]) / d) % 6 + 6) % 6; else if (mx === c[1]) h = (c[2] - c[0]) / d + 2; else h = (c[0] - c[1]) / d + 4;
    h /= 6; if (h < 0) h += 1;
  }
  return [h, s, l];
}
function h2c(p: number, q: number, t: number) {
  if (t < 0) t += 1; if (t > 1) t -= 1;
  if (t < 1 / 6) return p + (q - p) * 6 * t; if (t < 0.5) return q; if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6; return p;
}
function hsl2rgb([h, s, l]: V): V {
  if (s < 1e-5) return [l, l, l];
  const q = l < 0.5 ? l * (1 + s) : l + s - l * s, p = 2 * l - q;
  return [h2c(p, q, h + 1 / 3), h2c(p, q, h), h2c(p, q, h - 1 / 3)];
}

const manifest: any[] = [];
for (const ctl of IMAGE_CONTROLS) {
  const u = buildUniforms(createDefaultParams(ctl.id));
  const packed = packChain(u.chain);
  const hueOn = u.hueCorDh.some((v) => v !== 0) || u.hueCorDs.some((v) => v !== 0);
  const buf = new Float32Array(N * N * N * 3);
  let o = 0;
  for (let b = 0; b < N; b++) for (let g = 0; g < N; g++) for (let r = 0; r < N; r++) {
    let c = toLin([r / (N - 1), g / (N - 1), b / (N - 1)]);
    // hl/sh correction is off in default params
    c = [0, 1, 2].map((ch) => curveAt(packed.curves[0], ch, c[ch])) as V;
    packed.mats.forEach((m, i) => {
      c = [m[0] * c[0] + m[1] * c[1] + m[2] * c[2], m[3] * c[0] + m[4] * c[1] + m[5] * c[2], m[6] * c[0] + m[7] * c[1] + m[8] * c[2]];
      c = [0, 1, 2].map((ch) => curveAt(packed.curves[i + 1], ch, c[ch])) as V;
    });
    let x = toSrgb(c);
    x = x.map((v) => scurve(v, u.sCurve)) as V;
    x = x.map((v) => v * (u.whitePoint - u.blackLift) + u.blackLift) as V;
    x = x.map((v) => Math.pow(clamp(v), u.gamma)) as V;
    const y2 = luma(x);
    x = x.map((v, i) => v + u.shadowTint[i] * (1 - smooth(0, 0.6, y2)) + u.highlightTint[i] * smooth(0.4, 1, y2)) as V;
    const yl = luma(x);
    x = x.map((v) => yl + (v - yl) * u.satMul) as V;
    if (Math.abs(u.hueDeg) > 0.01) x = hueRotate(x, u.hueDeg);
    if (hueOn && !u.mono) {
      const hsl = rgb2hsl(x.map((v) => clamp(v)) as V);
      const hd = hsl[0] * 360; const D = u.hueCorDh, S = u.hueCorDs;
      const seg = [[0, 52, 0, 1], [52, 120, 1, 2], [120, 185, 2, 3], [185, 230, 3, 4], [230, 295, 4, 5], [295, 360, 5, 0]].find((s) => hd < s[1])!;
      const t = (hd - seg[0]) / (seg[1] - seg[0]);
      const dh = D[seg[2]] + (D[seg[3]] - D[seg[2]]) * t, ds = S[seg[2]] + (S[seg[3]] - S[seg[2]]) * t;
      const w = smooth(0.05, 0.14, hsl[1]);
      hsl[0] = ((hsl[0] + (dh / 360) * w + 1) % 1); hsl[1] = clamp(hsl[1] * (1 + ds * w));
      x = hsl2rgb(hsl);
    }
    if (u.mono) {
      const m = Math.max(x[0], 0) * u.monoWeights[0] + Math.max(x[1], 0) * u.monoWeights[1] + Math.max(x[2], 0) * u.monoWeights[2];
      const mid = 1 - Math.abs(2 * m - 1);
      x = [m + u.toningTint[0] * mid, m + u.toningTint[1] * mid, m + u.toningTint[2] * mid];
    }
    for (const v of x) buf[o++] = clamp(v);
  }
  writeFileSync(join(out, `gr_${ctl.id}.lut`), Buffer.from(buf.buffer));
  manifest.push({ id: ctl.id, label: ctl.label, mono: !!ctl.base.mono, localContrast: u.localContrastAmt, grain: u.grainAmt });
}
writeFileSync(join(out, 'gr_manifest.json'), JSON.stringify(manifest, null, 1));
console.log(manifest.map((m) => m.id).join(' '));
