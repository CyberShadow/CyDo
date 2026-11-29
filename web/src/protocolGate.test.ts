import { describe, expect, it } from "vitest";
import { classifyProtocolMismatch } from "./protocolGate";

describe("classifyProtocolMismatch", () => {
  it.each([
    {
      name: "reloads a stale page",
      local: "page",
      server: "disk",
      attempt: null,
      expected: "reload",
    },
    {
      name: "requires a server restart when the page already matches disk",
      local: "disk",
      server: "disk",
      attempt: { from: "disk", to: "disk" },
      expected: "stale_server",
    },
    {
      name: "requires a server restart for a dev page without a build ID",
      local: "",
      server: "disk",
      attempt: null,
      expected: "stale_server",
    },
    {
      name: "requires a server restart for an unknown server build",
      local: "page",
      server: null,
      attempt: null,
      expected: "stale_server",
    },
    {
      name: "requires a server restart for an empty server build ID",
      local: "page",
      server: "",
      attempt: null,
      expected: "stale_server",
    },
    {
      name: "stops after attempting the same reload",
      local: "page",
      server: "disk",
      attempt: { from: "page", to: "disk" },
      expected: "reload_failed",
    },
    {
      name: "allows a reload when the disk build changes",
      local: "page",
      server: "disk",
      attempt: { from: "page", to: "older-disk" },
      expected: "reload",
    },
    {
      name: "allows a reload when the page build changes",
      local: "page",
      server: "disk",
      attempt: { from: "older-page", to: "disk" },
      expected: "reload",
    },
  ])("$name", ({ local, server, attempt, expected }) => {
    expect(classifyProtocolMismatch(local, server, attempt)).toBe(expected);
  });
});
