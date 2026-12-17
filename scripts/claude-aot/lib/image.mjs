import { readFileSync } from "node:fs";
import { resolveInput } from "./artifacts.mjs";

const shared = {
  sectionTable: 112,
  section: {
    starts: 1,
    longStrings: 12,
    text: 13,
    constants: 15,
    headers: 17,
    program: 22,
    stubs: 23,
  },
  program: { firstEnvironment: 32, layouts: 84, allocations: 108 },
  layout: { shape: 8, fieldCount: 16, fields: 32, stride: 12 },
  string: { stride: 24, length: 4, address: 8, flags: 16 },
  allocationStride: 6,
  stubStride: 16,
};
const formats = new Map([
  [
    5,
    {
      ...shared,
      stamps: [0x955c78f48289f061n],
      sectionCount: 27,
      functionCount: 328,
      functionsEnd: 336,
      placedCount: 572,
    },
  ],
  [
    6,
    {
      ...shared,
      // The second stamp is from the stripped fixture in spike 67814.
      stamps: [0x5544a5dc03aa5c31n, 0x604d664c4df796e9n],
      sectionCount: 28,
      functionCount: 336,
      functionsEnd: 344,
      placedCount: 580,
    },
  ],
]);
const missingImage = "no page-aligned BUNAOT01 image (pre-AOT build?)";
const number24 = 0xffffff;

function requireCheck(ok, message) {
  if (!ok) throw new Error(message);
}

function graphImage(data) {
  const u32 = (offset) => data.readUInt32LE(offset);
  const u64 = (offset) => Number(data.readBigUInt64LE(offset));
  requireCheck(
    data.length >= 64 &&
      data.toString("latin1", 0, 6) === "\x7fELF\x02\x01" &&
      data.readUInt16LE(18) === 62,
    "expected a little-endian x86-64 ELF",
  );
  const sections = u64(40);
  const stride = data.readUInt16LE(58);
  const count = data.readUInt16LE(60);
  const namesIndex = data.readUInt16LE(62);
  requireCheck(
    stride === 64 &&
      namesIndex < count &&
      sections + stride * count <= data.length,
    "ELF section directory range",
  );
  const namesRow = sections + stride * namesIndex;
  const names = u64(namesRow + 24);
  const namesSize = u64(namesRow + 32);
  requireCheck(names + namesSize <= data.length, "ELF section names range");
  for (let i = 0; i < count; i++) {
    const row = sections + stride * i;
    const name = names + u32(row);
    if (
      name + 5 > names + namesSize ||
      data.toString("latin1", name, name + 5) !== ".bun\0"
    )
      continue;
    const base = u64(row + 24) + 8;
    requireCheck(base <= data.length, "invalid .bun graph offset");
    const size = u64(base - 8);
    requireCheck(
      size >= 48 && size + 8 <= u64(row + 32) && base + size <= data.length,
      "invalid .bun graph length",
    );
    const trailer = base + size - 16;
    requireCheck(
      data.toString("latin1", trailer, trailer + 16) === "\n---- Bun! ----\n",
      "invalid Bun graph trailer",
    );
    const footer = trailer - 32;
    const table = base + u32(footer + 8);
    const tableSize = u32(footer + 12);
    const flags = u32(footer + 28);
    requireCheck(flags & 0x4000, missingImage);
    requireCheck(
      base + u64(footer) === footer &&
        tableSize % 52 === 0 &&
        table + tableSize <= footer,
      "unsupported Bun compiled-program graph",
    );
    const modules = tableSize / 52;
    let record = table + tableSize;
    if (flags & 0x20) record += modules * 4;
    if (flags & 0x40) {
      requireCheck(
        record + 4 <= footer,
        "Bun builtin cache count outside graph",
      );
      record += 4 + u32(record) * 12;
    }
    requireCheck(
      record + 20 <= footer,
      "Bun compiled-program record outside graph",
    );
    const image = base + u32(record + 4);
    const imageSize = u32(record + 8);
    requireCheck(
      imageSize >= 76 && image % 4096 === 0 && image + imageSize <= footer,
      "Bun compiled-program image range",
    );
    requireCheck(
      data.toString("latin1", image, image + 8) === "BUNAOT01",
      "BUNAOT01 image magic",
    );
    return {
      image,
      imageSize,
      bun: base - 8,
      footer,
      flags,
      modules,
    };
  }
  throw new Error(missingImage);
}

export function readImage(path) {
  return parseImage(readFileSync(path));
}

export function parseImage(data) {
  const graph = graphImage(data);
  const { image, imageSize } = graph;
  const version = data.readUInt32LE(image + 72);
  const stamp = data.readBigUInt64LE(image + 8);
  const check = (ok, message) =>
    requireCheck(
      ok,
      `BUNAOT01 version ${version} stamp 0x${stamp.toString(16).padStart(16, "0")}: ${message}`,
    );
  const format = formats.get(version);
  check(format, "unsupported format");
  check(format.stamps.includes(stamp), "unsupported stamp");

  const u32 = (offset) => data.readUInt32LE(offset);
  const u64 = (offset) => data.readBigUInt64LE(offset);
  check(
    u64(image + 32) === BigInt(imageSize) &&
      imageSize >= format.placedCount + 4,
    "image size",
  );
  const imageAddress = u64(image + 56);
  const codeOffset = Number(u64(image + 40));
  const codeSize = Number(u64(image + 48));
  check(codeOffset + codeSize <= imageSize, "code range");
  const codeBase = image + codeOffset;

  const sections = Array.from({ length: format.sectionCount }, (_, index) => {
    const entry = image + format.sectionTable + 8 * index;
    const offset = u32(entry);
    const size = u32(entry + 4);
    check(offset + size <= imageSize, `section ${index} range`);
    return data.subarray(image + offset, image + offset + size);
  });
  const { starts, longStrings, text, constants, headers, program, stubs } =
    Object.fromEntries(
      Object.entries(format.section).map(([name, index]) => [
        name,
        sections[index],
      ]),
    );
  check(
    program.length >= format.program.allocations + 8,
    "ProgramTables header range",
  );
  check(program.toString("latin1", 0, 4) === "CYPD", "ProgramTables magic");
  check(headers.length % format.string.stride === 0, "StringHeaders stride");
  const directory = table(format.program.layouts, 4);
  const firstEnvironment = program.readUInt32LE(
    format.program.firstEnvironment,
  );
  check(
    firstEnvironment > 0 && firstEnvironment * 4 <= directory.length,
    "layout directory count",
  );
  const allocations = table(
    format.program.allocations,
    format.allocationStride,
  );
  const placedCount = u32(image + format.placedCount);
  check(
    constants.length % 4 === 0 && placedCount * 8 <= constants.length,
    "StringConstants placed count",
  );
  const functionCount = u32(image + format.functionCount);
  const groups = 4 * Math.floor((functionCount + 2) / 2);
  check(
    groups + 4 * Math.floor((functionCount + 32) / 32) <= starts.length,
    "FunctionStarts group range",
  );
  check(stubs.length % format.stubStride === 0, "StubAddresses stride");

  const addressOfText =
    imageAddress + BigInt(text.byteOffset - data.byteOffset - image);

  function stringHeader(index) {
    const { stride, length, address, flags } = format.string;
    const row = index * stride;
    check(
      Number.isInteger(index) && index >= 0 && row < headers.length,
      "StringHeaders index",
    );
    const count = headers.readUInt32LE(row + length);
    if (count === 0) return "";
    const offset = Number(
      headers.readBigUInt64LE(row + address) - addressOfText,
    );
    const latin1 = headers.readUInt32LE(row + flags) & 4;
    const end = offset + count * (latin1 ? 1 : 2);
    check(offset >= 0 && end <= text.length, "StringHeaders text range");
    return text.toString(latin1 ? "latin1" : "utf16le", offset, end);
  }
  const names = Array.from(
    { length: headers.length / format.string.stride },
    (_, index) => stringHeader(index),
  );

  function table(offset, stride) {
    const start = program.readUInt32LE(offset);
    const count = program.readUInt32LE(offset + 4);
    check(
      start + stride * count <= program.length,
      `ProgramTables range at +${offset}`,
    );
    return program.subarray(start, start + stride * count);
  }

  const layouts = new Map();
  const record = format.layout;
  for (let shape = 1; shape < firstEnvironment; shape++) {
    const offset = directory.readUInt32LE(4 * shape);
    if (offset === 0) continue;
    check(offset + record.fields <= program.length, "layout record range");
    check(
      program.readUInt32LE(offset + record.shape) === shape,
      "layout shape ID",
    );
    const count = program.readUInt16LE(offset + record.fieldCount);
    check(
      offset + record.fields + count * record.stride <= program.length,
      "layout field range",
    );
    const fields = [];
    for (let i = 0; i < count; i++) {
      const field = offset + record.fields + i * record.stride;
      const name = names[program.readUInt32LE(field) & number24];
      check(name !== undefined, "layout field name index");
      fields.push({
        name,
        flags: program.readUInt16LE(field + 4),
        slot: program.readUInt32LE(field + 8),
      });
    }
    layouts.set(shape, fields);
  }

  const allocationShapes = Uint32Array.from(
    { length: allocations.length / format.allocationStride },
    (_, index) => allocations.readUIntLE(index * format.allocationStride, 3),
  );

  // One trailing hash word per placed constant.
  const constantCount = constants.length / 4 - placedCount;
  function stringConstant(index) {
    check(
      Number.isInteger(index) && index >= 0 && index < constantCount,
      "StringConstants index",
    );
    const word = constants.readUInt32LE(index * 4);
    if (index < placedCount) {
      const offset = word >>> 7;
      const end = offset + (word & 127);
      check(end <= text.length, "placed constant text range");
      return text.toString("latin1", offset, end);
    }
    if (word === 0) return "";
    const number = word & number24;
    if (!(word & 0x08000000)) {
      check(number < names.length, "StringConstants header index");
      return names[number];
    }
    check(word >>> 31 === 0, "unsupported coded StringConstants word");
    const row = number * 4;
    check(row + 4 <= longStrings.length, "LongStrings index");
    const range = longStrings.readUInt32LE(row);
    const shortLength = range & 255;
    check(
      shortLength || row + 12 <= longStrings.length,
      "LongStrings extended range",
    );
    const offset = shortLength
      ? range >>> 8
      : longStrings.readUInt32LE(row + 4);
    const length = shortLength || longStrings.readUInt32LE(row + 8);
    const wide = word & 0x01000000;
    const end = offset + length * (wide ? 2 : 1);
    check(end <= text.length, "LongStrings text range");
    return text.toString(wide ? "utf16le" : "latin1", offset, end);
  }

  const functionStarts = new Uint32Array(functionCount + 1);
  functionStarts[functionCount] = u32(image + format.functionsEnd);
  for (let i = 0; i < functionCount; i++) {
    const group = starts.readUInt32LE(groups + 4 * Math.floor(i / 32));
    if (group & 0x80000000) {
      const word = groups + 4 * ((group & 0x7fffffff) + (i % 32));
      check(word + 4 <= starts.length, "FunctionStarts wide group range");
      functionStarts[i] = starts.readUInt32LE(word);
    } else {
      functionStarts[i] = group + starts.readUInt16LE(2 * i);
    }
  }
  check(
    functionStarts[functionCount] <= codeSize &&
      functionStarts.every(
        (start, index) => index === 0 || start >= functionStarts[index - 1],
      ),
    "FunctionStarts order or functionsEnd range",
  );

  const stubByAddress = new Map();
  for (let row = 0; row < stubs.length; row += format.stubStride) {
    stubByAddress.set(stubs.readUInt32LE(row + 8), stubs.readBigUInt64LE(row));
  }

  const code = data.subarray(codeBase, codeBase + codeSize);
  function slice(lo, hi) {
    check(
      Number.isInteger(lo) &&
        Number.isInteger(hi) &&
        lo >= 0 &&
        lo <= hi &&
        hi <= code.length,
      "code slice range",
    );
    return code.subarray(lo, hi);
  }

  return {
    code,
    graph,
    version,
    stamp,
    sections,
    strings: names,
    layouts,
    allocationCount: allocationShapes.length,
    allocationShape: (index) => allocationShapes[index],
    placedCount,
    constantCount,
    stringConstant,
    stubs: stubByAddress,
    functionStarts,
    slice,
  };
}

export function bunRevisions(data, graph) {
  const pattern =
    /Bun v1\.\d+\.\d+(?: \([a-f0-9]{9}\) Linux x64|-[\w.-]+\+[a-f0-9]{9} \(Linux x64\))/g;
  // The runtime build string is outside the embedded graph.
  const runtime = data.toString("latin1", 0, graph.bun);
  return [
    ...new Set(Array.from(runtime.matchAll(pattern), ([revision]) => revision)),
  ].sort();
}

export async function layoutsCommand([input], { field }) {
  const cli = await resolveInput(input);
  const image = readImage(cli.path);
  const fields = new Set(field);
  const matches = new Map(
    [...image.layouts].filter(([, layout]) =>
      layout.some(({ name }) => fields.has(name)),
    ),
  );
  const allocations = new Map([...matches.keys()].map((shape) => [shape, []]));
  for (let index = 0; index < image.allocationCount; index++) {
    allocations
      .get(image.allocationShape(index))
      ?.push(`0x${index.toString(16)}`);
  }

  console.log(`${cli.label}: ${cli.path}`);
  for (const [shape, layout] of matches) {
    console.log(
      `Shape ${shape}, allocations: ${allocations.get(shape).join(", ") || "none"}`,
    );
    for (const { name, slot, flags } of layout) {
      console.log(
        `  ${JSON.stringify(name)} slot 0x${slot.toString(16)}, flags 0x${flags.toString(16)}`,
      );
    }
  }
}
