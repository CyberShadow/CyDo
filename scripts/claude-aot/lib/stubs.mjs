import { disassemble, hex } from "./disasm.mjs";

// Sampling and corroboration thresholds from spike 67834.
const sampleSize = 64;
const minimumVerified = 32;
const minimumObserved = 16;
const minimumAgreement = 0.9;
const moveLimit = 20;
const stubBytes = 128;

export function immediateCall(image, instructions, index) {
  const move = instructions[index];
  const call = instructions[index + 1];
  if (
    move.mnemonic !== "mov" ||
    !/^bf[0-9a-f]{8}$/.test(move.bytes) ||
    !move.operands.endsWith(",%edi") ||
    call?.mnemonic !== "call" ||
    !/^e8[0-9a-f]{8}$/.test(call.bytes) ||
    !call.operands.startsWith("0x")
  )
    return;
  return {
    immediate: image.code.readUInt32LE(move.address + 1),
    target: Number(call.operands),
  };
}

export function scanCalls(image) {
  const { code, functionStarts: starts } = image;
  const groups = new Map();
  for (let fn = 0; fn < starts.length - 1; fn++) {
    for (
      let address = starts[fn], end = starts[fn + 1] - 10;
      address <= end;
      address++
    ) {
      if (code[address] !== 0xbf || code[address + 5] !== 0xe8) continue;
      const target = address + 10 + code.readInt32LE(address + 6);
      if (!groups.has(target)) groups.set(target, []);
      groups
        .get(target)
        .push({ fn, address, immediate: code.readUInt32LE(address + 1) });
    }
  }
  return [...groups].sort((a, b) => b[1].length - a[1].length);
}

export function functionInstructions(image, fn) {
  const lo = image.functionStarts[fn];
  return disassemble(image.slice(lo, image.functionStarts[fn + 1]), lo);
}

// Include the terminating instruction so the matcher can check how the path
// ends. A matcher must explicitly select a branch to inspect its destination.
function linearPath(body, start = 0) {
  const end = body.findIndex(
    ({ mnemonic, operands }, index) =>
      index >= start &&
      /^(?:(?:bnd|notrack|repz?|repnz|data16|addr32|rex\.W) )*(?:(?:l?jmp|[il]?ret)[qlw]?\b|(?:l?call)[qlw]? +\*|(?:ud2|hlt|int3)\b)/.test(
        `${mnemonic} ${operands}`,
      ),
  );
  return body.slice(start, end < 0 ? body.length : end + 1);
}

function branchPath(body, branch) {
  const start = body.findIndex(
    ({ address }) => hex(address) === branch.operands,
  );
  return start < 0 ? [] : linearPath(body, start);
}

function bumpAllocation(body) {
  const fast = linearPath(body);
  if (fast.at(-1)?.mnemonic !== "ret") return;
  const pick = fast.findIndex(
    ({ mnemonic, operands }) =>
      mnemonic === "mov" && /^0x18\(%r10\),%r\w+$/.test(operands),
  );
  if (pick < 0) return;
  const register = fast[pick].operands.split(",")[1];
  if (
    fast[pick + 1]?.mnemonic !== "cmp" ||
    fast[pick + 1].operands !== `0x20(%r10),${register}` ||
    fast[pick + 2]?.mnemonic !== "jae"
  )
    return;
  const advance = fast.find(
    ({ mnemonic, operands }, index) =>
      index > pick + 2 &&
      /^addq?$/.test(mnemonic) &&
      operands.endsWith(",0x18(%r10)"),
  );
  if (!advance) return;
  const size = /^\$(0x[0-9a-f]+),/.exec(advance.operands)?.[1];
  const capacity = size ? Number(size) : Infinity;
  const shape =
    fast[0].mnemonic === "mov" &&
    /\(%r13\),%r9$/.test(fast[0].operands) &&
    fast[1].mnemonic === "movslq" &&
    fast[1].operands === "(%r9,%rdi,4),%r10" &&
    fast.some(
      ({ mnemonic, operands }, i) =>
        mnemonic === "movups" &&
        operands === "(%r9),%xmm15" &&
        fast[i + 1]?.mnemonic === "movups" &&
        fast[i + 1].operands === `%xmm15,(${register})`,
    );
  const cell =
    Number.isFinite(capacity) &&
    fast.some(
      ({ mnemonic, operands }) =>
        mnemonic === "mov" && operands === "(%r10,%rdi,8),%r10",
    ) &&
    fast.some(
      ({ mnemonic, operands }) =>
        mnemonic === "mov" && operands === `%r10,0x8(${register})`,
    );
  return {
    kind: shape
      ? "shape allocator"
      : cell
        ? `${capacity}-byte cell allocator`
        : "unknown stub",
    register,
    capacity,
    cell,
  };
}

function stringLoader(body) {
  const fast = linearPath(body);
  const [lookup, test, branch, rebuild, store] = fast;
  if (
    lookup?.mnemonic !== "mov" ||
    !/^0x[0-9a-f]+\(%r13,%rdi,4\),%r11d$/.test(lookup.operands) ||
    test?.mnemonic !== "test" ||
    test.operands !== "%r11d,%r11d" ||
    branch?.mnemonic !== "je" ||
    rebuild?.mnemonic !== "lea"
  )
    return;
  const destination = /^\(%r14,%r11,8\),(%r\w+)$/.exec(rebuild.operands)?.[1];
  const end = fast.length - 1;
  if (!destination || (end !== 4 && end !== 5) || fast[end].mnemonic !== "ret")
    return;
  const slow = branchPath(body, branch);
  const slowEnd = slow.length - 1;
  if (slow.at(-1)?.mnemonic !== "ret") return;
  const call = slow.findIndex(
    ({ mnemonic, operands }) =>
      mnemonic === "call" && operands.startsWith("0x"),
  );
  if (
    call < 1 ||
    call >= slowEnd ||
    slow[call - 1].mnemonic !== "mov" ||
    slow[call - 1].operands !== "%rdi,%rax"
  )
    return;
  const helper = Number(slow[call].operands);
  if (
    end === 4 &&
    (destination === "%rax" ||
      slow
        .slice(call + 1, slowEnd)
        .some(
          ({ mnemonic, operands }) =>
            mnemonic === "mov" && operands === `%rax,${destination}`,
        ))
  )
    return { destination, helper };
  const slot = /^%r11,((?:0x[0-9a-f]+)?\(%r\w+\))$/.exec(store.operands)?.[1];
  if (
    end === 5 &&
    destination === "%r11" &&
    store.mnemonic === "mov" &&
    slot &&
    slow[slowEnd - 1].mnemonic === "mov" &&
    slow[slowEnd - 1].operands === `%rdi,${slot}`
  ) {
    return { destination: slot, helper };
  }
}

function stringTableHelper(body) {
  const [index, address, cached, test, miss] = linearPath(body);
  if (
    index?.mnemonic !== "mov" ||
    index.operands !== "%eax,%r10d" ||
    address?.mnemonic !== "lea" ||
    address.operands !== "0x0(%r13,%r10,4),%r11" ||
    cached?.mnemonic !== "mov" ||
    !/^0x[0-9a-f]+\(%r11\),%eax$/.test(cached.operands) ||
    test?.mnemonic !== "test" ||
    test.operands !== "%eax,%eax" ||
    miss?.mnemonic !== "je"
  )
    return false;
  const [table, lookup] = branchPath(body, miss);
  return (
    table?.mnemonic === "mov" &&
    /^0x[0-9a-f]+\(%r13\),%r11$/.test(table.operands) &&
    lookup?.mnemonic === "mov" &&
    lookup.operands === "(%r11,%r10,4),%eax"
  );
}

function afterRegisterMoves(body) {
  for (const [index, { mnemonic, operands }] of body.entries()) {
    if (mnemonic !== "mov") return index;
    const [source, destination] = operands.split(",");
    if (!registerBase.has(source) || !registerBase.has(destination))
      return index;
  }
  return body.length;
}

function selectorDispatch(body, start) {
  const path = linearPath(body, start);
  const [receiver, branch] = path;
  const guarded =
    receiver?.mnemonic === "test" &&
    /^%(rax|rdx),0x68\(%r13\)$/.test(receiver.operands) &&
    branch?.mnemonic === "jne";
  const [lookup, descriptor, compare, ...dispatch] = path.slice(
    guarded ? 2 : 0,
  );
  if (lookup?.mnemonic !== "movzwl" || descriptor?.mnemonic !== "mov")
    return false;
  if (guarded && lookup.operands === "0x0(%r13,%r10,1),%r12d") {
    return /^-0x[0-9a-f]+\(%r13,%r12,8\),%r\w+d$/.test(descriptor.operands);
  }
  if (lookup.operands !== "0x0(%r13,%rdi,1),%r9d") return false;
  if (descriptor.operands === "(%rax),%r12d") {
    const [checkShape, mismatch, loadSlot] = dispatch;
    return (
      compare?.mnemonic === "or" &&
      compare.operands === "$0x8,%r12d" &&
      checkShape?.mnemonic === "cmp" &&
      /^%r12d,-0x[0-9a-f]+\(%r13,%r9,8\)$/.test(checkShape.operands) &&
      mismatch?.mnemonic === "jne" &&
      loadSlot?.mnemonic === "mov" &&
      /^-0x[0-9a-f]+\(%r13,%r9,8\),%ecx$/.test(loadSlot.operands)
    );
  }
  if (
    descriptor.operands === "0xc(%rdx),%r10d" &&
    compare?.mnemonic === "xor" &&
    /^-0x[0-9a-f]+\(%r13,%r9,8\),%r10d$/.test(compare.operands)
  ) {
    const [mismatch] = dispatch;
    return (
      guarded ||
      (mismatch?.mnemonic === "jne" &&
        selectorTypeDispatch(body, branchPath(body, mismatch)))
    );
  }
  return (
    /^-0x[0-9a-f]+\(%r13,%r9,8\),%r12d$/.test(descriptor.operands) &&
    compare?.mnemonic === "sub" &&
    compare.operands === "(%rdx),%r12d" &&
    (guarded || selectorCasesAfterTypeCheck(body, dispatch))
  );
}

function selectorTypeDispatch(body, path) {
  const [type, compare, ...dispatch] = path;
  return (
    type?.mnemonic === "mov" &&
    /^-0x[0-9a-f]+\(%r13,%r9,8\),%r12d$/.test(type.operands) &&
    compare?.mnemonic === "sub" &&
    compare.operands === "(%rdx),%r12d" &&
    selectorCasesAfterTypeCheck(body, dispatch)
  );
}

function selectorCasesAfterTypeCheck(body, path) {
  const [branch] = path;
  return (
    (branch?.mnemonic === "je" || branch?.mnemonic === "jne") &&
    (selectorCases(path.slice(1)) ||
      (branch.mnemonic === "jne" && selectorCases(branchPath(body, branch))))
  );
}

function selectorCases(path) {
  return path.some(({ mnemonic, operands }, index) => {
    if (
      mnemonic !== "mov" ||
      !/^-0x[0-9a-f]+\(%r13,%r9,8\),%ecx$/.test(operands)
    )
      return false;
    const next = path[index + 1];
    return (
      (next?.mnemonic === "jmp" &&
        /^\*0x[0-9a-f]+\(%r13,%r12,8\)$/.test(next.operands)) ||
      (path[index - 2]?.mnemonic === "cmp" &&
        path[index - 2].operands === "$0xf,%r12d" &&
        path[index - 1].mnemonic === "ja" &&
        next?.mnemonic === "cmp" &&
        next.operands === "$0x2,%r12d" &&
        path[index + 2]?.mnemonic === "jb" &&
        path[index + 3]?.mnemonic === "je")
    );
  });
}

export function stubClassifier(image) {
  const bodies = new Map();
  function body(target) {
    if (!bodies.has(target)) {
      bodies.set(
        target,
        disassemble(
          image.slice(
            target,
            Math.min(
              target + stubBytes,
              target < image.functionStarts[0]
                ? image.functionStarts[0]
                : image.code.length,
            ),
          ),
          target,
        ),
      );
    }
    return bodies.get(target);
  }

  const classifications = new Map();
  function allocator(target) {
    return bumpAllocation(body(target));
  }

  function selector(target) {
    const instructions = body(target);
    const start = afterRegisterMoves(instructions);
    if (selectorDispatch(instructions, start)) return true;
    const jump = instructions[start];
    if (jump?.mnemonic !== "jmp" || !jump.operands.startsWith("0x"))
      return false;
    const destination = Number(jump.operands);
    if (destination >= image.functionStarts[0]) return false;
    const tail = body(destination);
    return selectorDispatch(tail, afterRegisterMoves(tail));
  }

  function classify(target) {
    if (classifications.has(target)) return classifications.get(target);
    let result = { kind: "unknown stub" };
    if (target >= 0 && target < image.functionStarts[0]) {
      const prefix = image.code.toString("hex", target, target + 4);
      if (/^4d8b(?:8d|95)/.test(prefix)) {
        result = allocator(target) ?? result;
      } else if (prefix === "458b9cbd") {
        const loader = stringLoader(body(target));
        if (
          loader &&
          loader.helper >= 0 &&
          loader.helper < image.functionStarts[0] &&
          stringTableHelper(body(loader.helper))
        )
          result = { kind: "string loader", destination: loader.destination };
      } else if (
        /^(?:(?:66)?(?:4[0-9a-f])?8[89ab][c-f]|e[9b]|49854568|49855568|450fb74c)/.test(
          prefix,
        ) &&
        selector(target)
      ) {
        result = { kind: "indirect dispatch: UNRESOLVED" };
      }
    }
    classifications.set(target, result);
    return result;
  }
  return { classify, allocator };
}

const registerNames = [
  ["rax", "eax", "ax", "al", "ah"],
  ["rbx", "ebx", "bx", "bl", "bh"],
  ["rcx", "ecx", "cx", "cl", "ch"],
  ["rdx", "edx", "dx", "dl", "dh"],
  ["rsi", "esi", "si", "sil"],
  ["rdi", "edi", "di", "dil"],
  ["rbp", "ebp", "bp", "bpl"],
  ["rsp", "esp", "sp", "spl"],
  ...Array.from({ length: 8 }, (_, i) =>
    ["", "d", "w", "b"].map((suffix) => `r${i + 8}${suffix}`),
  ),
];
const registerBase = new Map(
  registerNames.flatMap((group) =>
    group.map((name) => [`%${name}`, `%${group[0]}`]),
  ),
);

export function fieldStores(instructions, callIndex, register) {
  const aliases = new Set([register]);
  const stores = [];
  for (const instruction of instructions.slice(
    callIndex + 1,
    callIndex + 1 + moveLimit,
  )) {
    const { bytes, mnemonic, operands, address } = instruction;
    if (!/^mov(?:abs|q|l|b|w|zbl|slq)?$/.test(mnemonic)) break;
    const split = operands.lastIndexOf(",");
    const destination = operands.slice(split + 1);
    const base = registerBase.get(destination);
    const wide = /^(?:48|49|4c|4d)/.test(bytes);
    if (base) {
      if (wide && mnemonic === "mov" && aliases.has(operands.slice(0, split)))
        aliases.add(base);
      else aliases.delete(base);
      if (!aliases.size) break;
    }
    const match = /,(0x[0-9a-f]+)\((%r\w+)\)$/.exec(operands);
    if (match && wide && aliases.has(match[2]) && Number(match[1]) >= 0x10) {
      stores.push({ slot: Number(match[1]), address });
    }
  }
  return stores;
}

export function scoreAllocator(
  image,
  sites,
  { register, capacity },
  instructions,
) {
  const distinct = new Map();
  for (const site of sites) {
    if (distinct.has(site.immediate)) continue;
    const layout = image.layouts.get(image.allocationShape(site.immediate));
    const slots = layout
      ?.map(({ slot }) => slot)
      .filter((slot) => slot >= 0x10 && slot % 8 === 0);
    if (slots?.length)
      distinct.set(site.immediate, { ...site, slots: new Set(slots) });
  }
  const eligible = [...distinct.values()];
  const sampled = Math.min(sampleSize, eligible.length);
  const samples = Array.from(
    { length: sampled },
    (_, i) => eligible[Math.floor((i * eligible.length) / sampled)],
  );
  const nullScores = new Array(Math.max(0, sampled - 1)).fill(0);
  let verified = 0;
  let observed = 0;
  let hits = 0;
  for (const [k, site] of samples.entries()) {
    const ins = instructions(site.fn);
    const index = ins.findIndex(({ address }) => address === site.address);
    if (index < 0 || !immediateCall(image, ins, index)) continue;
    verified++;
    const stores = fieldStores(ins, index + 1, register);
    if (!stores.length) continue;
    observed++;
    const agrees = (slots) =>
      stores.every(({ slot }) => slot + 8 <= capacity && slots.has(slot));
    if (agrees(site.slots)) hits++;
    for (let j = 1; j < sampled; j++) {
      if (agrees(samples[(k + j) % sampled].slots)) nullScores[j - 1]++;
    }
  }
  const nullMean =
    nullScores.reduce((sum, score) => sum + score, 0) /
    (nullScores.length || 1);
  const nullMax = Math.max(0, ...nullScores);
  return {
    sampled,
    verified,
    observed,
    hits,
    nullMean,
    nullMax,
    corroborated:
      verified >= minimumVerified &&
      observed >= minimumObserved &&
      hits / observed >= minimumAgreement &&
      hits > nullMax,
  };
}
