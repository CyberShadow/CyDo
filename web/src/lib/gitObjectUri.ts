type GitObjectUri =
  | { hash: string; repositories: string[] }
  | { reason: string };

export function isGitObjectHash(hash: string): boolean {
  return /^(?:[0-9a-f]{4,40}|[0-9a-f]{64})$/i.test(hash);
}

export function parseGitObjectUri(rest: string): GitObjectUri {
  if (rest.includes("#")) {
    return { reason: "file paths inside commits are not supported yet" };
  }
  const queryStart = rest.indexOf("?");
  const hash = queryStart === -1 ? rest : rest.slice(0, queryStart);
  if (!isGitObjectHash(hash)) {
    return {
      reason: `invalid commit hash \`${hash}\`: expected 4–40 or 64 hex digits`,
    };
  }
  const repositories: string[] = [];
  if (queryStart !== -1) {
    for (const param of rest.slice(queryStart + 1).split("&")) {
      const separator = param.indexOf("=");
      if (separator < 1 || separator === param.length - 1) {
        return { reason: "malformed query" };
      }
      let key: string;
      let value: string;
      try {
        key = decodeURIComponent(param.slice(0, separator));
        value = decodeURIComponent(param.slice(separator + 1));
      } catch {
        return { reason: "malformed percent escape" };
      }
      if (["branch", "signedby", "type", "encoding"].includes(key)) {
        return { reason: `\`${key}\` is not supported yet` };
      }
      if (key !== "repository") {
        return { reason: `unknown parameter \`${key}\`` };
      }
      if (value.includes("\0"))
        return { reason: "repository path contains NUL" };
      repositories.push(value);
    }
  }
  return { hash: hash.toLowerCase(), repositories };
}
