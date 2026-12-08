/* Minimal self-contained offline QR Code generator (Byte mode, EC Level M, Versions 1-10) */
(function (global) {
  "use strict";

  // Galois Field GF(256) with primitive polynomial 0x11D
  const EXP = new Uint8Array(512);
  const LOG = new Uint8Array(256);
  let x = 1;
  for (let i = 0; i < 255; i++) {
    EXP[i] = x;
    LOG[x] = i;
    x <<= 1;
    if (x & 0x100) x ^= 0x11d;
  }
  for (let i = 255; i < 512; i++) EXP[i] = EXP[i - 255];

  function gfMul(a, b) {
    if (a === 0 || b === 0) return 0;
    return EXP[LOG[a] + LOG[b]];
  }

  function rsGenerator(degree) {
    let poly = [1];
    for (let i = 0; i < degree; i++) {
      const next = new Array(poly.length + 1).fill(0);
      const factor = EXP[i];
      for (let j = 0; j < poly.length; j++) {
        next[j] ^= poly[j];
        next[j + 1] ^= gfMul(poly[j], factor);
      }
      poly = next;
    }
    return poly;
  }

  function rsRemainder(data, ecCount) {
    const gen = rsGenerator(ecCount);
    const msg = new Uint8Array(data.length + ecCount);
    msg.set(data);
    for (let i = 0; i < data.length; i++) {
      const factor = msg[i];
      if (factor !== 0) {
        for (let j = 0; j < gen.length; j++) {
          msg[i + j] ^= gfMul(gen[j], factor);
        }
      }
    }
    return Array.from(msg.slice(data.length));
  }

  // Version tables for EC Level M (versions 1..10):
  // [totalCodewords, ecPerBlock, [[numBlocks, dataCodewordsPerBlock], ...], alignmentPositions]
  const VERSIONS_M = {
    1:  [26,  10, [[1, 16]], []],
    2:  [44,  16, [[1, 28]], [6, 18]],
    3:  [70,  26, [[1, 44]], [6, 22]],
    4:  [100, 18, [[2, 32]], [6, 26]],
    5:  [134, 24, [[2, 43]], [6, 30]],
    6:  [172, 16, [[4, 27]], [6, 34]],
    7:  [196, 18, [[4, 31]], [6, 22, 38]],
    8:  [242, 22, [[2, 38], [2, 39]], [6, 24, 42]],
    9:  [292, 22, [[3, 36], [2, 37]], [6, 26, 46]],
    10: [346, 26, [[4, 43], [1, 44]], [6, 28, 50]],
  };

  function encodeData(bytes) {
    let ver = 1;
    let totalData = 0;
    for (ver = 1; ver <= 10; ver++) {
      const spec = VERSIONS_M[ver];
      totalData = spec[2].reduce((s, b) => s + b[0] * b[1], 0);
      const countBits = ver < 10 ? 8 : 16;
      const neededBits = 4 + countBits + bytes.length * 8;
      if (neededBits <= totalData * 8) break;
    }
    if (ver > 10) throw new Error("URL too long for QR");

    const bits = [];
    const pushBits = (val, len) => {
      for (let i = len - 1; i >= 0; i--) bits.push((val >>> i) & 1);
    };

    pushBits(0b0100, 4); // Byte mode
    pushBits(bytes.length, ver < 10 ? 8 : 16);
    for (const b of bytes) pushBits(b, 8);

    const maxBits = totalData * 8;
    const term = Math.min(4, maxBits - bits.length);
    for (let i = 0; i < term; i++) bits.push(0);
    while (bits.length % 8 !== 0) bits.push(0);

    const dataCodewords = [];
    for (let i = 0; i < bits.length; i += 8) {
      let byte = 0;
      for (let j = 0; j < 8; j++) byte = (byte << 1) | bits[i + j];
      dataCodewords.push(byte);
    }
    const padBytes = [0xec, 0x11];
    let pIdx = 0;
    while (dataCodewords.length < totalData) {
      dataCodewords.push(padBytes[pIdx++ % 2]);
    }

    const spec = VERSIONS_M[ver];
    const ecPerBlock = spec[1];
    const blocks = [];
    const ecBlocks = [];
    let offset = 0;
    for (const [count, dcw] of spec[2]) {
      for (let i = 0; i < count; i++) {
        const chunk = dataCodewords.slice(offset, offset + dcw);
        offset += dcw;
        blocks.push(chunk);
        ecBlocks.push(rsRemainder(chunk, ecPerBlock));
      }
    }

    const interleaved = [];
    const maxDcw = Math.max(...blocks.map((b) => b.length));
    for (let i = 0; i < maxDcw; i++) {
      for (const b of blocks) if (i < b.length) interleaved.push(b[i]);
    }
    for (let i = 0; i < ecPerBlock; i++) {
      for (const e of ecBlocks) interleaved.push(e[i]);
    }
    return { ver, codewords: interleaved, align: spec[3] };
  }

  function formatBits(mask) {
    // EC Level M = 00
    const data = (0b00 << 3) | mask;
    let rem = data << 10;
    const poly = 0b10100110111;
    for (let i = 14; i >= 10; i--) {
      if ((rem >>> i) & 1) rem ^= poly << (i - 10);
    }
    return ((data << 10) | rem) ^ 0b101010000010010;
  }

  function versionBits(ver) {
    let rem = ver << 12;
    const poly = 0b1111100100101;
    for (let i = 17; i >= 12; i--) {
      if ((rem >>> i) & 1) rem ^= poly << (i - 12);
    }
    return (ver << 12) | rem;
  }

  function makeMatrix(text) {
    const bytes = Array.from(new TextEncoder().encode(text));
    const { ver, codewords, align } = encodeData(bytes);
    const size = ver * 4 + 17;
    const mod = Array.from({ length: size }, () => new Int8Array(size)); // 0 empty, 1 light, 2 dark
    const isFunc = Array.from({ length: size }, () => new Uint8Array(size));

    const setFunc = (r, c, dark) => {
      if (r >= 0 && r < size && c >= 0 && c < size) {
        mod[r][c] = dark ? 2 : 1;
        isFunc[r][c] = 1;
      }
    };

    const drawFinder = (tr, tc) => {
      for (let r = -1; r <= 7; r++) {
        for (let c = -1; c <= 7; c++) {
          const rr = tr + r;
          const cc = tc + c;
          if (rr < 0 || rr >= size || cc < 0 || cc >= size) continue;
          const dark =
            (r >= 0 && r <= 6 && (c === 0 || c === 6)) ||
            (c >= 0 && c <= 6 && (r === 0 || r === 6)) ||
            (r >= 2 && r <= 4 && c >= 2 && c <= 4);
          setFunc(rr, cc, dark);
        }
      }
    };
    drawFinder(0, 0);
    drawFinder(0, size - 7);
    drawFinder(size - 7, 0);

    for (let i = 8; i < size - 8; i++) {
      setFunc(6, i, i % 2 === 0);
      setFunc(i, 6, i % 2 === 0);
    }

    // Alignment patterns
    for (const r of align) {
      for (const c of align) {
        if ((r === 6 && c === 6) || (r === 6 && c === size - 7) || (r === size - 7 && c === 6)) continue;
        for (let dr = -2; dr <= 2; dr++) {
          for (let dc = -2; dc <= 2; dc++) {
            const dark = Math.max(Math.abs(dr), Math.abs(dc)) !== 1;
            setFunc(r + dr, c + dc, dark);
          }
        }
      }
    }

    // Reserve format areas + dark module
    for (let i = 0; i <= 8; i++) {
      if (i !== 6) {
        setFunc(8, i, false);
        setFunc(i, 8, false);
      }
    }
    for (let i = size - 8; i < size; i++) {
      setFunc(8, i, false);
      setFunc(i, 8, false);
    }
    setFunc(size - 8, 8, true);

    if (ver >= 7) {
      const vb = versionBits(ver);
      for (let i = 0; i < 18; i++) {
        const bit = ((vb >>> i) & 1) === 1;
        const a = Math.floor(i / 3);
        const b = size - 11 + (i % 3);
        setFunc(a, b, bit);
        setFunc(b, a, bit);
      }
    }

    // Place data bits
    const allBits = [];
    for (const cw of codewords) {
      for (let i = 7; i >= 0; i--) allBits.push((cw >>> i) & 1);
    }
    let bitIdx = 0;
    let up = true;
    for (let right = size - 1; right >= 1; right -= 2) {
      if (right === 6) right = 5;
      for (let v = 0; v < size; v++) {
        const r = up ? size - 1 - v : v;
        for (let j = 0; j < 2; j++) {
          const c = right - j;
          if (!isFunc[r][c]) {
            const bit = bitIdx < allBits.length ? allBits[bitIdx++] : 0;
            mod[r][c] = bit ? 2 : 1;
          }
        }
      }
      up = !up;
    }

    const maskFns = [
      (r, c) => (r + c) % 2 === 0,
      (r, _c) => r % 2 === 0,
      (_r, c) => c % 3 === 0,
      (r, c) => (r + c) % 3 === 0,
      (r, c) => (Math.floor(r / 2) + Math.floor(c / 3)) % 2 === 0,
      (r, c) => ((r * c) % 2) + ((r * c) % 3) === 0,
      (r, c) => (((r * c) % 2) + ((r * c) % 3)) % 2 === 0,
      (r, c) => (((r + c) % 2) + ((r * c) % 3)) % 2 === 0,
    ];

    function applyFormat(grid, mask) {
      const fb = formatBits(mask);
      for (let i = 0; i <= 5; i++) grid[8][i] = ((fb >>> (14 - i)) & 1) ? 2 : 1;
      grid[8][7] = ((fb >>> 8) & 1) ? 2 : 1;
      grid[8][8] = ((fb >>> 7) & 1) ? 2 : 1;
      grid[7][8] = ((fb >>> 6) & 1) ? 2 : 1;
      for (let i = 0; i <= 5; i++) grid[5 - i][8] = ((fb >>> (5 - i)) & 1) ? 2 : 1;
      for (let i = 0; i <= 7; i++) grid[8][size - 1 - i] = ((fb >>> i) & 1) ? 2 : 1;
      for (let i = 0; i <= 6; i++) grid[size - 1 - i][8] = ((fb >>> (14 - i)) & 1) ? 2 : 1;
    }

    function penalty(grid) {
      let score = 0;
      for (let r = 0; r < size; r++) {
        let run = 1;
        for (let c = 1; c < size; c++) {
          if (grid[r][c] === grid[r][c - 1]) {
            run++;
          } else {
            if (run >= 5) score += 3 + (run - 5);
            run = 1;
          }
        }
        if (run >= 5) score += 3 + (run - 5);
      }
      for (let c = 0; c < size; c++) {
        let run = 1;
        for (let r = 1; r < size; r++) {
          if (grid[r][c] === grid[r - 1][c]) {
            run++;
          } else {
            if (run >= 5) score += 3 + (run - 5);
            run = 1;
          }
        }
        if (run >= 5) score += 3 + (run - 5);
      }
      for (let r = 0; r < size - 1; r++) {
        for (let c = 0; c < size - 1; c++) {
          const v = grid[r][c];
          if (v === grid[r][c + 1] && v === grid[r + 1][c] && v === grid[r + 1][c + 1]) score += 3;
        }
      }
      return score;
    }

    let bestGrid = null;
    let bestScore = Infinity;
    for (let m = 0; m < 8; m++) {
      const g = mod.map((row) => Int8Array.from(row));
      const fn = maskFns[m];
      for (let r = 0; r < size; r++) {
        for (let c = 0; c < size; c++) {
          if (!isFunc[r][c] && fn(r, c)) {
            g[r][c] = g[r][c] === 2 ? 1 : 2;
          }
        }
      }
      applyFormat(g, m);
      const sc = penalty(g);
      if (sc < bestScore) {
        bestScore = sc;
        bestGrid = g;
      }
    }

    return { size, grid: bestGrid };
  }

  function renderToCanvas(canvas, text, opts) {
    const options = Object.assign({ size: 220, margin: 3, dark: "#111827", light: "#ffffff" }, opts);
    const { size: n, grid } = makeMatrix(text);
    const total = n + options.margin * 2;
    const dpr = Math.min(window.devicePixelRatio || 1, 3);
    const px = Math.round(options.size * dpr);
    canvas.width = px;
    canvas.height = px;
    canvas.style.width = options.size + "px";
    canvas.style.height = options.size + "px";

    const ctx = canvas.getContext("2d");
    ctx.fillStyle = options.light;
    ctx.fillRect(0, 0, px, px);
    ctx.fillStyle = options.dark;
    const cell = px / total;
    for (let r = 0; r < n; r++) {
      for (let c = 0; c < n; c++) {
        if (grid[r][c] === 2) {
          const x0 = Math.floor((c + options.margin) * cell);
          const y0 = Math.floor((r + options.margin) * cell);
          const x1 = Math.ceil((c + options.margin + 1) * cell);
          const y1 = Math.ceil((r + options.margin + 1) * cell);
          ctx.fillRect(x0, y0, x1 - x0, y1 - y0);
        }
      }
    }
  }

  global.SlidePadQR = { makeMatrix, renderToCanvas };
})(window);
