/**
 * 二维码编码（原创实现，字节模式、纠错等级 M、版本 1-10）。
 * B站扫码登录要把 passport 返回的登录 URL 画成二维码给手机扫；
 * 官方 SDK 没有二维码生成组件，第三方库又要加依赖，故按 QR 规范
 * （ISO/IEC 18004）自写编码：数据码字 -> Reed-Solomon 纠错 ->
 * 交织 -> 功能图形/掩码/格式信息。只服务扫码登录这一处，
 * 输入是 ASCII URL，超长返回空矩阵由上层提示改网页登录。
 */

interface QrBlockSpec {
  count: number;
  dataCodewords: number;
}

interface QrVersionSpec {
  version: number;
  ecPerBlock: number;
  blocks: QrBlockSpec[];
  alignCenters: number[];
  remainderBits: number;
}

/** 纠错等级 M 的分块表（版本 1-10）：每块数据码字数与块数 */
const QR_VERSIONS: QrVersionSpec[] = [
  { version: 1, ecPerBlock: 10, blocks: [{ count: 1, dataCodewords: 16 }], alignCenters: [], remainderBits: 0 },
  { version: 2, ecPerBlock: 16, blocks: [{ count: 1, dataCodewords: 28 }], alignCenters: [6, 18], remainderBits: 7 },
  { version: 3, ecPerBlock: 26, blocks: [{ count: 1, dataCodewords: 44 }], alignCenters: [6, 22], remainderBits: 7 },
  { version: 4, ecPerBlock: 18, blocks: [{ count: 2, dataCodewords: 32 }], alignCenters: [6, 26], remainderBits: 7 },
  { version: 5, ecPerBlock: 24, blocks: [{ count: 2, dataCodewords: 43 }], alignCenters: [6, 30], remainderBits: 7 },
  { version: 6, ecPerBlock: 16, blocks: [{ count: 4, dataCodewords: 27 }], alignCenters: [6, 34], remainderBits: 7 },
  { version: 7, ecPerBlock: 18, blocks: [{ count: 4, dataCodewords: 31 }], alignCenters: [6, 22, 38], remainderBits: 0 },
  {
    version: 8, ecPerBlock: 22,
    blocks: [{ count: 2, dataCodewords: 38 }, { count: 2, dataCodewords: 39 }],
    alignCenters: [6, 24, 42], remainderBits: 0
  },
  {
    version: 9, ecPerBlock: 22,
    blocks: [{ count: 3, dataCodewords: 36 }, { count: 2, dataCodewords: 37 }],
    alignCenters: [6, 26, 46], remainderBits: 0
  },
  {
    version: 10, ecPerBlock: 26,
    blocks: [{ count: 4, dataCodewords: 43 }, { count: 1, dataCodewords: 44 }],
    alignCenters: [6, 28, 50], remainderBits: 0
  }
];

/** GF(256) 指数/对数表（本原多项式 x^8+x^4+x^3+x^2+1） */
const GF_EXP: number[] = new Array<number>(512).fill(0);
const GF_LOG: number[] = new Array<number>(256).fill(0);
let gfReady: boolean = false;

function gfInit(): void {
  if (gfReady) {
    return;
  }
  let x: number = 1;
  for (let i: number = 0; i < 255; i++) {
    GF_EXP[i] = x;
    GF_LOG[x] = i;
    x <<= 1;
    if ((x & 0x100) !== 0) {
      x ^= 0x11d;
    }
  }
  for (let i: number = 255; i < 512; i++) {
    GF_EXP[i] = GF_EXP[i - 255];
  }
  gfReady = true;
}

function gfMul(a: number, b: number): number {
  if (a === 0 || b === 0) {
    return 0;
  }
  return GF_EXP[GF_LOG[a] + GF_LOG[b]];
}

/** Reed-Solomon 生成多项式系数（最高次项省略） */
function rsGenerator(degree: number): number[] {
  let poly: number[] = [1];
  for (let i: number = 0; i < degree; i++) {
    const next: number[] = new Array<number>(poly.length + 1).fill(0);
    for (let j: number = 0; j < poly.length; j++) {
      next[j] ^= gfMul(poly[j], GF_EXP[i]);
      next[j + 1] ^= poly[j];
    }
    poly = next;
  }
  return poly;
}

function rsRemainder(data: number[], gen: number[]): number[] {
  const result: number[] = new Array<number>(gen.length - 1).fill(0);
  for (const b of data) {
    const factor: number = b ^ result.shift()!;
    result.push(0);
    for (let i: number = 0; i < result.length; i++) {
      result[i] ^= gfMul(gen[gen.length - 2 - i], factor);
    }
  }
  return result;
}

export class QrCode {
  /** 编码为模块矩阵（true=黑），失败返回空数组 */
  static encode(text: string): boolean[][] {
    gfInit();
    const bytes: number[] = [];
    for (let i: number = 0; i < text.length; i++) {
      const c: number = text.charCodeAt(i);
      if (c < 0x80) {
        bytes.push(c);
      } else if (c < 0x800) {
        bytes.push(0xc0 | (c >> 6));
        bytes.push(0x80 | (c & 0x3f));
      } else {
        bytes.push(0xe0 | (c >> 12));
        bytes.push(0x80 | ((c >> 6) & 0x3f));
        bytes.push(0x80 | (c & 0x3f));
      }
    }
    let spec: QrVersionSpec | null = null;
    let totalData: number = 0;
    for (const v of QR_VERSIONS) {
      let sum: number = 0;
      for (const b of v.blocks) {
        sum += b.count * b.dataCodewords;
      }
      const headerBits: number = v.version <= 9 ? 12 : 20;
      if (headerBits + bytes.length * 8 <= sum * 8) {
        spec = v;
        totalData = sum;
        break;
      }
    }
    if (spec === null) {
      return [];
    }
    // 数据位流：模式 0100 + 长度 + 数据 + 终止符 + 填充
    const bits: boolean[] = [];
    const pushBits = (value: number, len: number): void => {
      for (let i: number = len - 1; i >= 0; i--) {
        bits.push(((value >> i) & 1) === 1);
      }
    };
    pushBits(0x4, 4);
    pushBits(bytes.length, spec.version <= 9 ? 8 : 16);
    for (const b of bytes) {
      pushBits(b, 8);
    }
    const capacity: number = totalData * 8;
    const terminator: number = Math.min(4, capacity - bits.length);
    for (let i: number = 0; i < terminator; i++) {
      bits.push(false);
    }
    while (bits.length % 8 !== 0) {
      bits.push(false);
    }
    const dataCodewords: number[] = [];
    for (let i: number = 0; i < bits.length; i += 8) {
      let v: number = 0;
      for (let j: number = 0; j < 8; j++) {
        v = (v << 1) | (bits[i + j] ? 1 : 0);
      }
      dataCodewords.push(v);
    }
    const pads: number[] = [0xec, 0x11];
    let padIdx: number = 0;
    while (dataCodewords.length < totalData) {
      dataCodewords.push(pads[padIdx % 2]);
      padIdx++;
    }
    // 分块纠错 + 交织
    const gen: number[] = rsGenerator(spec.ecPerBlock);
    const dataBlocks: number[][] = [];
    const ecBlocks: number[][] = [];
    let offset: number = 0;
    for (const b of spec.blocks) {
      for (let i: number = 0; i < b.count; i++) {
        const block: number[] = dataCodewords.slice(offset, offset + b.dataCodewords);
        offset += b.dataCodewords;
        dataBlocks.push(block);
        ecBlocks.push(rsRemainder(block, gen));
      }
    }
    const finalBits: boolean[] = [];
    const pushByte = (v: number): void => {
      for (let i: number = 7; i >= 0; i--) {
        finalBits.push(((v >> i) & 1) === 1);
      }
    };
    let maxData: number = 0;
    for (const block of dataBlocks) {
      maxData = Math.max(maxData, block.length);
    }
    for (let i: number = 0; i < maxData; i++) {
      for (const block of dataBlocks) {
        if (i < block.length) {
          pushByte(block[i]);
        }
      }
    }
    for (let i: number = 0; i < spec.ecPerBlock; i++) {
      for (const block of ecBlocks) {
        pushByte(block[i]);
      }
    }
    for (let i: number = 0; i < spec.remainderBits; i++) {
      finalBits.push(false);
    }
    return QrCode.draw(spec, finalBits);
  }

  private static draw(spec: QrVersionSpec, dataBits: boolean[]): boolean[][] {
    const size: number = spec.version * 4 + 17;
    const modules: boolean[][] = [];
    const reserved: boolean[][] = [];
    for (let y: number = 0; y < size; y++) {
      modules.push(new Array<boolean>(size).fill(false));
      reserved.push(new Array<boolean>(size).fill(false));
    }
    const setFn = (x: number, y: number, dark: boolean): void => {
      if (x >= 0 && x < size && y >= 0 && y < size) {
        modules[y][x] = dark;
        reserved[y][x] = true;
      }
    };
    // 定位图形 + 分隔符
    const finder = (cx: number, cy: number): void => {
      for (let dy: number = -4; dy <= 4; dy++) {
        for (let dx: number = -4; dx <= 4; dx++) {
          const dist: number = Math.max(Math.abs(dx), Math.abs(dy));
          setFn(cx + dx, cy + dy, dist !== 2 && dist !== 4);
        }
      }
    };
    finder(3, 3);
    finder(size - 4, 3);
    finder(3, size - 4);
    // 定时图形
    for (let i: number = 0; i < size; i++) {
      if (!reserved[6][i]) {
        setFn(i, 6, i % 2 === 0);
      }
      if (!reserved[i][6]) {
        setFn(6, i, i % 2 === 0);
      }
    }
    // 校正图形
    const centers: number[] = spec.alignCenters;
    for (let i: number = 0; i < centers.length; i++) {
      for (let j: number = 0; j < centers.length; j++) {
        const skip: boolean = (i === 0 && j === 0) ||
          (i === 0 && j === centers.length - 1) ||
          (i === centers.length - 1 && j === 0);
        if (skip) {
          continue;
        }
        for (let dy: number = -2; dy <= 2; dy++) {
          for (let dx: number = -2; dx <= 2; dx++) {
            const dist: number = Math.max(Math.abs(dx), Math.abs(dy));
            setFn(centers[j] + dx, centers[i] + dy, dist !== 1);
          }
        }
      }
    }
    // 预留格式信息区 + 暗模块
    for (let i: number = 0; i < 9; i++) {
      if (!reserved[8][i]) {
        setFn(i, 8, false);
      }
      if (!reserved[i][8]) {
        setFn(8, i, false);
      }
    }
    for (let i: number = 0; i < 8; i++) {
      setFn(size - 1 - i, 8, false);
      setFn(8, size - 1 - i, false);
    }
    setFn(8, size - 8, true);
    // 版本信息（版本 >= 7）
    if (spec.version >= 7) {
      let rem: number = spec.version;
      for (let i: number = 0; i < 12; i++) {
        rem = (rem << 1) ^ (((rem >> 11) & 1) * 0x1f25);
      }
      const versionBits: number = (spec.version << 12) | (rem & 0xfff);
      for (let i: number = 0; i < 18; i++) {
        const dark: boolean = ((versionBits >> i) & 1) === 1;
        setFn(size - 11 + (i % 3), Math.floor(i / 3), dark);
        setFn(Math.floor(i / 3), size - 11 + (i % 3), dark);
      }
    }
    // 数据填充（之字形，自右下起，跳过第 6 列）
    let bitIdx: number = 0;
    let upward: boolean = true;
    for (let right: number = size - 1; right >= 1; right -= 2) {
      if (right === 6) {
        right = 5;
      }
      for (let vert: number = 0; vert < size; vert++) {
        const y: number = upward ? size - 1 - vert : vert;
        for (let j: number = 0; j < 2; j++) {
          const x: number = right - j;
          if (!reserved[y][x]) {
            modules[y][x] = bitIdx < dataBits.length ? dataBits[bitIdx] : false;
            bitIdx++;
          }
        }
      }
      upward = !upward;
    }
    // 选掩码：逐个试 8 种，罚分最低者（规范四规则）
    let bestMask: number = 0;
    let bestPenalty: number = Number.MAX_VALUE;
    let best: boolean[][] = modules;
    for (let mask: number = 0; mask < 8; mask++) {
      const trial: boolean[][] = modules.map((row: boolean[]) => row.slice());
      for (let y: number = 0; y < size; y++) {
        for (let x: number = 0; x < size; x++) {
          if (!reserved[y][x] && QrCode.maskBit(mask, x, y)) {
            trial[y][x] = !trial[y][x];
          }
        }
      }
      QrCode.drawFormat(trial, size, mask);
      const penalty: number = QrCode.penalty(trial, size);
      if (penalty < bestPenalty) {
        bestPenalty = penalty;
        bestMask = mask;
        best = trial;
      }
    }
    QrCode.drawFormat(best, size, bestMask);
    return best;
  }

  private static maskBit(mask: number, x: number, y: number): boolean {
    switch (mask) {
      case 0: return (x + y) % 2 === 0;
      case 1: return y % 2 === 0;
      case 2: return x % 3 === 0;
      case 3: return (x + y) % 3 === 0;
      case 4: return (Math.floor(y / 2) + Math.floor(x / 3)) % 2 === 0;
      case 5: return ((x * y) % 2) + ((x * y) % 3) === 0;
      case 6: return (((x * y) % 2) + ((x * y) % 3)) % 2 === 0;
      default: return (((x + y) % 2) + ((x * y) % 3)) % 2 === 0;
    }
  }

  /** 格式信息：纠错等级 M=00，BCH(15,5) + 掩码 0x5412 */
  private static drawFormat(modules: boolean[][], size: number, mask: number): void {
    const data: number = mask; // M 的等级位为 00
    let rem: number = data;
    for (let i: number = 0; i < 10; i++) {
      rem = (rem << 1) ^ (((rem >> 9) & 1) * 0x537);
    }
    const bits: number = ((data << 10) | (rem & 0x3ff)) ^ 0x5412;
    const getBit = (i: number): boolean => ((bits >> i) & 1) === 1;
    for (let i: number = 0; i <= 5; i++) {
      modules[8][i] = getBit(i);
    }
    modules[8][7] = getBit(6);
    modules[8][8] = getBit(7);
    modules[7][8] = getBit(8);
    for (let i: number = 9; i < 15; i++) {
      modules[14 - i][8] = getBit(i);
    }
    for (let i: number = 0; i < 8; i++) {
      modules[8][size - 1 - i] = getBit(i);
    }
    for (let i: number = 8; i < 15; i++) {
      modules[size - 15 + i][8] = getBit(i);
    }
    modules[size - 8][8] = true;
  }

  private static penalty(modules: boolean[][], size: number): number {
    let score: number = 0;
    // 规则一：同行/同列连续 5 个起罚
    for (let y: number = 0; y < size; y++) {
      let runColor: boolean = modules[y][0];
      let runLen: number = 1;
      for (let x: number = 1; x < size; x++) {
        if (modules[y][x] === runColor) {
          runLen++;
        } else {
          if (runLen >= 5) {
            score += runLen - 2;
          }
          runColor = modules[y][x];
          runLen = 1;
        }
      }
      if (runLen >= 5) {
        score += runLen - 2;
      }
    }
    for (let x: number = 0; x < size; x++) {
      let runColor: boolean = modules[0][x];
      let runLen: number = 1;
      for (let y: number = 1; y < size; y++) {
        if (modules[y][x] === runColor) {
          runLen++;
        } else {
          if (runLen >= 5) {
            score += runLen - 2;
          }
          runColor = modules[y][x];
          runLen = 1;
        }
      }
      if (runLen >= 5) {
        score += runLen - 2;
      }
    }
    // 规则二：2x2 同色块
    for (let y: number = 0; y < size - 1; y++) {
      for (let x: number = 0; x < size - 1; x++) {
        const c: boolean = modules[y][x];
        if (c === modules[y][x + 1] && c === modules[y + 1][x] && c === modules[y + 1][x + 1]) {
          score += 3;
        }
      }
    }
    // 规则三：类定位图形 1011101 前后 4 白
    const pattern: boolean[] = [true, false, true, true, true, false, true];
    for (let y: number = 0; y < size; y++) {
      for (let x: number = 0; x + 7 <= size; x++) {
        let match: boolean = true;
        for (let k: number = 0; k < 7; k++) {
          if (modules[y][x + k] !== pattern[k]) {
            match = false;
            break;
          }
        }
        if (match) {
          const before: boolean = x >= 4 && !modules[y][x - 1] && !modules[y][x - 2] &&
            !modules[y][x - 3] && !modules[y][x - 4];
          const after: boolean = x + 11 <= size && !modules[y][x + 7] && !modules[y][x + 8] &&
            !modules[y][x + 9] && !modules[y][x + 10];
          if (before || after) {
            score += 40;
          }
        }
      }
    }
    for (let x: number = 0; x < size; x++) {
      for (let y: number = 0; y + 7 <= size; y++) {
        let match: boolean = true;
        for (let k: number = 0; k < 7; k++) {
          if (modules[y + k][x] !== pattern[k]) {
            match = false;
            break;
          }
        }
        if (match) {
          const before: boolean = y >= 4 && !modules[y - 1][x] && !modules[y - 2][x] &&
            !modules[y - 3][x] && !modules[y - 4][x];
          const after: boolean = y + 11 <= size && !modules[y + 7][x] && !modules[y + 8][x] &&
            !modules[y + 9][x] && !modules[y + 10][x];
          if (before || after) {
            score += 40;
          }
        }
      }
    }
    // 规则四：黑白比例偏离 50%
    let dark: number = 0;
    for (let y: number = 0; y < size; y++) {
      for (let x: number = 0; x < size; x++) {
        if (modules[y][x]) {
          dark++;
        }
      }
    }
    const percent: number = dark * 100 / (size * size);
    const lower: number = Math.floor(percent / 5) * 5;
    const upper: number = lower + 5;
    score += Math.min(Math.abs(lower - 50) / 5, Math.abs(upper - 50) / 5) * 10;
    return score;
  }
}
