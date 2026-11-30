import { expect, it } from "vitest";
import { splitMessageHashes } from "./gitMessage";

it("splits standalone hashes without changing surrounding text", () => {
  const between = `)\n0xabc1234 fix_abc1234 abc1234z `;
  const longWord = "a".repeat(41);
  expect(
    splitMessageHashes(
      `fix abc1234 (see DEADBEEF00${between}abc1234. ${longWord} abc1234`,
    ),
  ).toEqual([
    "fix ",
    "abc1234",
    " (see ",
    "DEADBEEF00",
    between,
    "abc1234",
    `. ${longWord} `,
    "abc1234",
    "",
  ]);
});

it("recognizes a hash adjacent to punctuation", () => {
  expect(splitMessageHashes("r:0123456.")).toEqual(["r:", "0123456", "."]);
});
