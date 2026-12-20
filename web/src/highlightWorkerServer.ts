import type { ThemedToken } from "shiki";
import { tokenizeInProcess, type ShikiTheme } from "./highlightEngine";

export interface TokenRequest {
  id: number;
  code: string;
  lang: string;
  theme: ShikiTheme;
}

export interface TokenReply {
  id: number;
  tokens: ThemedToken[][] | null;
}

export function serveTokenRequests(port: {
  onmessage: ((event: MessageEvent<TokenRequest>) => void) | null;
  postMessage: (reply: TokenReply) => void;
}) {
  port.onmessage = ({ data: { id, code, lang, theme } }) => {
    void tokenizeInProcess(code, lang, theme)
      .catch((error: unknown) => {
        console.warn("Shiki: failed to tokenize", error);
        return null;
      })
      .then((tokens) => {
        port.postMessage({ id, tokens });
      });
  };
}
