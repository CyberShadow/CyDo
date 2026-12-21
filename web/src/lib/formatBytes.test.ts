import { expect, it } from "vitest";
import { formatBytes } from "./formatBytes";

it.each([
  [0, "0 B"],
  [-123, "-123 B"],
  [-1572864, "-1.5 MiB"],
  [1023, "1023 B"],
  [1024, "1 KiB"],
  [1048576, "1 MiB"],
])("formats %s bytes as %s", (bytes, formatted) => {
  expect(formatBytes(bytes)).toBe(formatted);
});
