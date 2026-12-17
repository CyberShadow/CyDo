import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

export const hex = (number) =>
  `${number < 0 ? "-" : ""}0x${Math.abs(number).toString(16)}`;

export function disassemble(code, lo) {
  const directory = mkdtempSync(join(tmpdir(), "claude-aot-"));
  const fragment = join(directory, "function.bin");
  try {
    writeFileSync(fragment, code);
    const output = execFileSync(
      "objdump",
      [
        "-D",
        "-b",
        "binary",
        "-m",
        "i386:x86-64",
        "--insn-width=16",
        "-z",
        `--adjust-vma=${lo}`,
        fragment,
      ],
      {
        encoding: "utf8",
        env: { ...process.env, LC_ALL: "C" },
        maxBuffer: 16 * 1024 * 1024,
      },
    );

    const instructions = [];
    for (const line of output.split("\n")) {
      const match =
        /^\s*([\da-f]+):\s+([\da-f]{2}(?: [\da-f]{2})*) *\t\s*(\S+)(?:\s+(.*))?$/.exec(
          line,
        );
      if (match) {
        const [, address, bytes, mnemonic, operands = ""] = match;
        instructions.push({
          address: Number.parseInt(address, 16),
          bytes: bytes.trim().split(" ").join(""),
          mnemonic,
          operands,
        });
      }
    }
    let offset = 0;
    for (const { address, bytes } of instructions) {
      const end = offset + bytes.length / 2;
      if (
        address !== lo + offset ||
        bytes !== code.toString("hex", offset, end)
      )
        throw new Error("objdump address or bytes differ from function slice");
      offset = end;
    }
    if (offset !== code.length)
      throw new Error("objdump parser did not account for every function byte");
    return instructions;
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}
