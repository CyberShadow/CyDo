function encodeMarkdownEntities(value: string): string {
  return value.replaceAll("&", "&amp;").replaceAll("\u00a0", "&nbsp;");
}

export function encodeMarkdownText(value: string): string {
  return encodeMarkdownEntities(value)
    .replace(/[\\`*_~[\]<>|]/g, "\\$&")
    .replace(/^( {0,3})([#=+-])/gm, "$1\\$2")
    .replace(/^( {0,3}\d+)([.)])(?= )/gm, "$1\\$2");
}

export function encodeMarkdownDestination(value: string): string {
  const encoded = encodeMarkdownEntities(value)
    .replaceAll("\r", "&#13;")
    .replaceAll("\n", "&#10;");
  return /[\s()<>]/.test(encoded)
    ? "<" + encoded.replace(/[\\<>]/g, "\\$&") + ">"
    : encoded.replaceAll("\\", "\\\\");
}

export function encodeMarkdownDefinitionDestination(value: string): string {
  const encoded = encodeMarkdownEntities(value).replace(
    /[\\<>\s]/g,
    (character) => `&#${character.charCodeAt(0)};`,
  );
  return encoded || "<>";
}

export function encodeMarkdownTitle(value: string | null | undefined): string {
  if (value == null) return "";
  const encoded = encodeMarkdownEntities(value).replace(
    /[\\'"()\r\n]/g,
    (character) => `&#${character.charCodeAt(0)};`,
  );
  return ` "${encoded}"`;
}
