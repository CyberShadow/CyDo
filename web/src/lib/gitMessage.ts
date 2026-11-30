export function splitMessageHashes(text: string): string[] {
  return text.split(/((?<![0-9A-Za-z_])[0-9A-Fa-f]{7,40}(?![0-9A-Za-z_]))/g);
}
