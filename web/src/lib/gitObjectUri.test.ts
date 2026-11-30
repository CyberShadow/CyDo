import { expect, it } from "vitest";
import { parseGitObjectUri } from "./gitObjectUri";

it.each(["ABCD", "9C1CB40D", "A".repeat(40), "B".repeat(64)])(
  "normalizes the commit hash %s",
  (hash) => {
    expect(parseGitObjectUri(hash)).toEqual({
      hash: hash.toLowerCase(),
      repositories: [],
    });
  },
);

it("decodes repository parameters in order and preserves literal plus signs", () => {
  expect(
    parseGitObjectUri(
      "abcd?repository=%2Fa+b&repository=../r&repository=%2Fa+b",
    ),
  ).toEqual({ hash: "abcd", repositories: ["/a+b", "../r", "/a+b"] });
});

it.each([
  ["xyz", "invalid commit hash"],
  ["abc", "invalid commit hash"],
  ["a".repeat(41), "invalid commit hash"],
  ["a".repeat(63), "invalid commit hash"],
  ["latest", "invalid commit hash"],
  ["abcd#README", "file paths inside commits"],
  ["abcd?type=commit", "not supported yet"],
  ["abcd?foo=1", "unknown parameter"],
  ["abcd?", "malformed query"],
  ["abcd?repository", "malformed query"],
  ["abcd?repository=", "malformed query"],
  ["abcd?=x", "malformed query"],
  ["abcd?repository=/a&&", "malformed query"],
  ["abcd?repository=%zz", "malformed percent escape"],
  ["abcd?repository=/a%00b", "NUL"],
])("rejects %j with a reason containing %j", (uri, reason) => {
  expect(parseGitObjectUri(uri)).toHaveProperty(
    "reason",
    expect.stringContaining(reason),
  );
});
