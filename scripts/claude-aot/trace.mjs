import { readFileSync } from "node:fs";
import { resolveInput } from "./lib/artifacts.mjs";
import { hex } from "./lib/disasm.mjs";
import { parseImage } from "./lib/image.mjs";
import {
  fieldStores,
  functionInstructions,
  immediateCall,
  scanCalls,
  scoreAllocator,
  stubClassifier,
} from "./lib/stubs.mjs";

async function openImage(input) {
  const cli = await resolveInput(input);
  const data = readFileSync(cli.path);
  let image;
  try {
    image = parseImage(data);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 2;
    return;
  }
  console.log(`${cli.label}: ${cli.path}`);
  return image;
}

function callGroups(image, classify) {
  return scanCalls(image).map(([target, sites]) => ({
    target,
    sites,
    stub: classify(target),
  }));
}

function printTargets(groups) {
  console.error("Top call targets (raw immediate-call byte pairs):");
  for (const { target, sites, stub } of groups.slice(0, 10)) {
    console.error(
      `  ${hex(target)}  ${sites.length}  ${stub.kind}${assertion(stub)}`,
    );
  }
  console.error(
    "Run selfcheck for the whole-image histogram and allocation scores.",
  );
  process.exitCode = 2;
}

export async function selfcheckCommand([input]) {
  const image = await openImage(input);
  if (!image) return;
  const { classify } = stubClassifier(image);
  const groups = callGroups(image, classify);
  const counts = new Map();
  console.log(
    "target,candidate_pairs,allocation_index_in_range,string_index_in_range,body",
  );
  for (const { target, sites, stub } of groups) {
    let allocations = 0;
    let strings = 0;
    for (const { immediate } of sites) {
      if (immediate < image.allocationCount) allocations++;
      if (immediate < image.constantCount) strings++;
    }
    counts.set(stub.kind, (counts.get(stub.kind) ?? 0) + 1);
    console.log(
      `${hex(target)},${sites.length},${allocations},${strings},${stub.kind}`,
    );
  }
  console.log("Stub families:", Object.fromEntries(counts));

  const cache = new Map();
  function instructions(fn) {
    if (!cache.has(fn)) {
      if (cache.size === 24) cache.delete(cache.keys().next().value);
      cache.set(fn, functionInstructions(image, fn));
    }
    return cache.get(fn);
  }

  console.log(
    "target,return,sampled,verified,observed,hits,null_mean,null_max,corroborated",
  );
  let corroborated = false;
  for (const { target, sites, stub } of groups) {
    if (stub.kind !== "shape allocator" && !stub.cell) continue;
    const score = scoreAllocator(image, sites, stub, instructions);
    const { sampled, verified, observed, hits, nullMean, nullMax } = score;
    if (stub.kind === "shape allocator" && score.corroborated)
      corroborated = true;
    console.log(
      `${hex(target)},${stub.register},${sampled},${verified},${observed},${hits},${nullMean.toFixed(2)},${nullMax},${score.corroborated}`,
    );
  }
  const missing = [
    "shape allocator",
    "string loader",
    "indirect dispatch: UNRESOLVED",
  ].filter((kind) => !counts.has(kind));
  if (!groups.some(({ stub }) => stub.cell)) missing.push("cell allocator");
  if (missing.length || !corroborated) {
    if (missing.length)
      console.error(`Empty stub families: ${missing.join(", ")}`);
    if (!corroborated)
      console.error(
        "No shape allocator reached 90% observed slot agreement above the rotated null maximum.",
      );
    printTargets(groups);
  }
}

function numberOption(value, name, min, max = Number.MAX_SAFE_INTEGER) {
  const number = Number(value);
  if (
    !/^(?:\d+|0x[\da-f]+)$/i.test(value) ||
    !Number.isSafeInteger(number) ||
    number < min ||
    number > max
  ) {
    throw new Error(
      `Invalid --${name}: ${value}; expected an integer in [${min}, ${max}]`,
    );
  }
  return number;
}

function validateSite(image, instructions, index, site, layout, field, stub) {
  if (index < 0 || !immediateCall(image, instructions, index))
    return { failure: "pair is not on instruction boundaries" };
  if (stub.kind !== "shape allocator") return { failure: stub.kind };
  const namesBySlot = new Map();
  for (const { slot, name } of layout) {
    if (!namesBySlot.has(slot)) namesBySlot.set(slot, new Set());
    namesBySlot.get(slot).add(name);
  }
  const requested = layout
    .filter(({ name }) => name === field)
    .map(({ slot }) => slot);
  if (requested.every((slot) => slot + 8 > stub.capacity)) {
    return { failure: "requested slot exceeds allocator capacity" };
  }
  const stores = fieldStores(instructions, index + 1, stub.register);
  const matchingStores = stores.filter(({ slot }) => requested.includes(slot));
  if (!matchingStores.length)
    return { failure: "no tracked store at the requested slot" };
  for (const { slot } of stores) {
    if (!namesBySlot.has(slot))
      return { failure: `tracked store at ${hex(slot)} outside the layout` };
    if (slot + 8 > stub.capacity)
      return {
        failure: `tracked store at ${hex(slot)} exceeds allocator capacity`,
      };
  }
  return {
    validated: matchingStores.some(
      ({ slot }) => namesBySlot.get(slot).size === 1,
    ),
    allocation: `allocation ${hex(site.immediate)}, shape ${image.allocationShape(site.immediate)}, returns ${stub.register}${assertion(stub)}, fields ${JSON.stringify(layout.map(({ name }) => name))}`,
    stores: stores.map(({ address, slot }) => {
      const names = [...namesBySlot.get(slot)];
      return [
        address,
        names.length === 1
          ? `store ${names[0]}`
          : `ambiguous slot ${hex(slot)}: ${names.join(" | ")}`,
      ];
    }),
  };
}

function assertion(stub) {
  return stub.asserted ? " (user-asserted)" : "";
}

function printFunction(
  image,
  fn,
  instructions,
  labels,
  anchors,
  full,
  validated,
) {
  const lo = image.functionStarts[fn];
  const hi = image.functionStarts[fn + 1];
  console.log(
    `Function ${fn}, ${hex(lo)}–${hex(hi)}, ${hi - lo} bytes${validated ? "" : " (not validated)"}`,
  );
  let previous = -1;
  for (const [
    index,
    { address, bytes, mnemonic, operands },
  ] of instructions.entries()) {
    if (!full && !anchors.has(index)) continue;
    if (previous >= 0 && index !== previous + 1) console.log("  …");
    previous = index;
    const label = labels.get(address);
    console.log(
      `${hex(address)}  ${bytes.padEnd(30)} ${mnemonic.padEnd(10)} ${operands}${label ? `  # ${label}` : ""}`,
    );
  }
}

export async function traceCommand([input, field], options) {
  const image = await openImage(input);
  if (!image) return;
  const window =
    options.window === undefined
      ? 24
      : numberOption(options.window, "window", 1);
  const fnFilter =
    options.function === undefined
      ? undefined
      : numberOption(
          options.function,
          "function",
          0,
          image.functionStarts.length - 2,
        );
  const { classify: classifyBody, allocator } = stubClassifier(image);
  const requests = [];
  for (const [option, kind] of [
    ["allocator", "shape allocator"],
    ["string-loader", "string loader"],
  ]) {
    const addresses = (options[option] ?? []).map((value) =>
      numberOption(value, option, 0, image.code.length - 1),
    );
    if (!addresses.length) continue;
    if (addresses.length > 1) {
      console.error(
        `Repeated --${option} assertions (user-asserted): ${addresses.map(hex).join(", ")}`,
      );
      process.exitCode = 2;
      return;
    }
    const [address] = addresses;
    requests.push({ option, kind, address });
  }
  if (requests.length === 2 && requests[0].address === requests[1].address) {
    const { address } = requests[0];
    const flags = requests
      .map(({ option, kind }) => `--${option} (${kind})`)
      .join(" and ");
    console.error(
      `Conflicting stub assertions at ${hex(address)} (user-asserted): ${flags}. Automatic classification: ${classifyBody(address).kind}`,
    );
    process.exitCode = 2;
    return;
  }
  const overrides = new Map();
  for (const { option, kind, address } of requests) {
    const detected = classifyBody(address);
    if (detected.kind !== "unknown stub" && detected.kind !== kind) {
      console.error(
        `--${option} ${hex(address)} (user-asserted): cannot assert ${kind} for a recognized ${detected.kind}`,
      );
      process.exitCode = 2;
      return;
    }
    const body =
      option === "allocator" && detected.kind === "unknown stub"
        ? allocator(address)
        : detected;
    overrides.set(address, {
      ...body,
      kind,
      asserted: true,
    });
  }
  const classify = (target) => overrides.get(target) ?? classifyBody(target);
  const groups = callGroups(image, classify);
  for (const [address, stub] of overrides) {
    if (stub.kind === "shape allocator" && !stub.register) {
      console.error(
        `--allocator ${hex(address)}${assertion(stub)}: cannot derive return register and capacity from the body`,
      );
      printTargets(groups);
      return;
    }
  }
  for (const kind of ["shape allocator", "string loader"]) {
    if (groups.some(({ target }) => classifyBody(target).kind === kind))
      continue;
    const calledAssertion = groups.some(({ target, sites, stub }) => {
      if (!stub.asserted || stub.kind !== kind) return false;
      return sites.some(({ fn, address }) => {
        const instructions = functionInstructions(image, fn);
        const index = instructions.findIndex((i) => i.address === address);
        return (
          index >= 0 &&
          immediateCall(image, instructions, index)?.target === target
        );
      });
    });
    if (!calledAssertion) {
      console.error(`No ${kind} family found.`);
      printTargets(groups);
      return;
    }
  }

  const layouts = new Map(
    [...image.layouts].filter(([, fields]) =>
      fields.some(({ name }) => name === field),
    ),
  );
  const allocations = new Map();
  for (let index = 0; index < image.allocationCount; index++) {
    const layout = layouts.get(image.allocationShape(index));
    if (layout) allocations.set(index, layout);
  }

  const functions = new Map();
  for (const { target, sites, stub } of groups) {
    for (const site of sites) {
      if (
        allocations.has(site.immediate) &&
        (fnFilter === undefined || fnFilter === site.fn)
      ) {
        if (!functions.has(site.fn)) functions.set(site.fn, []);
        functions.get(site.fn).push({ ...site, target, stub });
      }
    }
  }

  let validated = 0;
  let candidates = 0;
  for (const [fn, sites] of [...functions].sort(([a], [b]) => a - b)) {
    const instructions = functionInstructions(image, fn);
    const indices = new Map(
      instructions.map(({ address }, index) => [address, index]),
    );
    const labels = new Map();
    const anchors = new Set();
    function addWindow(index) {
      const start = Math.max(0, index - Math.floor(window / 2));
      for (
        let line = start;
        line < Math.min(start + window, instructions.length);
        line++
      )
        anchors.add(line);
    }
    let hasValidatedSite = false;
    for (const site of sites) {
      candidates++;
      const index = indices.get(site.address) ?? -1;
      const result = validateSite(
        image,
        instructions,
        index,
        site,
        allocations.get(site.immediate),
        field,
        site.stub,
      );
      const failure =
        result.failure ??
        (result.validated ? undefined : "requested slot is ambiguous");
      if (failure) {
        console.error(
          `Rejected function ${fn}, pair ${hex(site.address)}, allocation ${hex(site.immediate)}, target ${hex(site.target)}${assertion(site.stub)}: ${failure}`,
        );
      }
      if (result.failure) continue;
      hasValidatedSite ||= result.validated;
      labels.set(
        instructions[index + 1].address,
        failure
          ? `${result.allocation} (not validated: ${failure})`
          : result.allocation,
      );
      addWindow(index + 1);
      for (const [address, label] of result.stores) {
        labels.set(address, label);
        if (!anchors.has(indices.get(address))) addWindow(indices.get(address));
      }
    }
    if (!anchors.size) continue;
    if (hasValidatedSite) validated++;
    for (const [index, instruction] of instructions.entries()) {
      if (!/^(call|jmp)q?$/.test(instruction.mnemonic)) continue;
      const { address, operands } = instruction;
      if (operands.startsWith("*")) {
        labels.set(address, "UNRESOLVED indirect");
      } else if (operands.startsWith("0x") && !labels.has(address)) {
        const stub = classify(Number(operands));
        const pair =
          stub.kind === "string loader" &&
          index > 0 &&
          immediateCall(image, instructions, index - 1);
        if (pair) {
          if (pair.immediate >= image.constantCount) {
            labels.set(
              address,
              `string loader${assertion(stub)}: invalid StringConstants index ${pair.immediate}`,
            );
          } else {
            const literal = image.stringConstant(pair.immediate);
            labels.set(
              address,
              `string load${assertion(stub)}: StringConstants[${pair.immediate}] = ${JSON.stringify(literal)} → ${stub.destination ?? "unspecified destination"}`,
            );
          }
          addWindow(index);
        } else if (
          stub.asserted ||
          (stub.kind !== "shape allocator" &&
            stub.kind !== "string loader" &&
            Number(operands) < image.functionStarts[0])
        ) {
          labels.set(address, `${stub.kind}${assertion(stub)}`);
        }
      }
    }
    printFunction(
      image,
      fn,
      instructions,
      labels,
      anchors,
      options.full,
      hasValidatedSite,
    );
  }
  console.log(
    `${validated} validated function(s) for ${JSON.stringify(field)} from ${candidates} raw candidate(s)`,
  );
  if (!validated) process.exitCode = 1;
}
