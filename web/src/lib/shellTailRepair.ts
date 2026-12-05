type Here = { delimiter: string; stripTabs: boolean };
type Context = {
  closer: string;
  endsShellToken: boolean;
  mode: "shell" | "single" | "double" | "ansi" | "parameter" | "arithmetic";
  wordStart: boolean;
  comment: boolean;
  pending: Here[];
  body: Here[];
};

export function shellTailRepair(
  text: string,
): { cut: number; closer: string } | null {
  const stack: Context[] = [];
  function push(mode: Context["mode"], closer: string, endsShellToken = false) {
    stack.push({
      mode,
      closer,
      endsShellToken,
      wordStart: true,
      comment: false,
      pending: [],
      body: [],
    });
  }
  push("shell", "");
  // The suffix from tail holds only blanks, continuations and at most one token.
  let tail: number | null = null;
  let token = false;
  function authored() {
    tail = null;
    token = false;
  }
  let closer = "";
  let terminatorAtEnd = false;
  for (let i = 0; i < text.length; ) {
    const context = stack.at(-1)!;
    const c = text[i]!;
    if (context.body.length) {
      const here = context.body[0]!;
      const end = text.indexOf("\n", i);
      const line = text
        .slice(i, end < 0 ? text.length : end)
        .replace(/\r$/, "");
      const bodyText = here.stripTabs ? line.replace(/^\t+/, "") : line;
      if (/[^ \t\r]/.test(line) || bodyText === here.delimiter) authored();
      if (bodyText === here.delimiter) {
        context.body.shift();
        terminatorAtEnd = end < 0;
      }
      i = end < 0 ? text.length : end + 1;
      continue;
    }
    if (context.comment) {
      if (c !== "\n") {
        i++;
        continue;
      }
      context.comment = false;
    }
    if (context.closer && text.startsWith(context.closer, i)) {
      if (context.pending.length) return null;
      authored();
      stack.pop();
      if (context.endsShellToken) stack.at(-1)!.wordStart = true;
      i += context.closer.length;
      continue;
    }
    if (context.mode === "single") {
      i++;
      continue;
    }
    if (c === "\\") {
      const continuation =
        context.mode === "ansi"
          ? undefined
          : /^\r?\n/.exec(text.slice(i + 1))?.[0];
      if (continuation !== undefined || i + 1 === text.length) tail ??= i;
      else {
        authored();
        context.wordStart = false;
      }
      i += 1 + (continuation?.length ?? 1);
      continue;
    }
    if (context.mode === "ansi") {
      i++;
      continue;
    }
    if (context.mode === "shell") {
      if (c === "#" && context.wordStart) {
        authored();
        context.comment = true;
        i++;
        continue;
      }
      if (c === "\n") {
        context.body = context.pending;
        context.pending = [];
      }
      if (/[ \t\r\n]/.test(c)) {
        context.wordStart = true;
        i++;
        continue;
      }
      if ((c === "<" || c === ">") && text[i + 1] === "(") {
        authored();
        context.wordStart = false;
        push("shell", ")");
        i += 2;
        continue;
      }
      const fd = context.wordStart
        ? /^[0-9]+(?=[<>](?!\())/.exec(text.slice(i))?.[0]
        : undefined;
      const operatorStart = i + (fd?.length ?? 0);
      const operator = /^(<<<|<<-?|>>|<>|>\||[<>]&|&>>?|[<>]|\|[&|]?|&&)/.exec(
        text.slice(operatorStart),
      )?.[0];
      if (operator) {
        if (token) tail = null;
        tail ??= i;
        token = true;
        i = operatorStart + operator.length;
        context.wordStart = true;
        if (operator === "<<" || operator === "<<-") {
          i += /^[ \t]*/.exec(text.slice(i))![0].length;
          const word =
            text[i] === "#"
              ? undefined
              : /^(?:'[^']*'|"[^"]*"|\\[^\r\n]|[^\s'"\\;|&()<>])+/.exec(
                  text.slice(i),
                )?.[0];
          const partial =
            word === undefined
              ? /^(['"])([A-Za-z_][A-Za-z0-9_]*)(?![\s\S])/.exec(text.slice(i))
              : null;
          if (partial) {
            context.pending.push({
              delimiter: partial[2]!,
              stripTabs: operator === "<<-",
            });
            closer = partial[1]!;
            authored();
            i = text.length;
          } else if (word && !/['"\\]/.test(text[i + word.length] ?? "")) {
            context.pending.push({
              delimiter: word.replace(
                /'([^']*)'|"([^"]*)"|\\(.)/g,
                (_, a: string | undefined, b: string | undefined, d: string) =>
                  a ?? b ?? d,
              ),
              stripTabs: operator === "<<-",
            });
            authored();
            i += word.length;
          }
        }
        continue;
      }
      if (/[;&)]/.test(c)) {
        authored();
        context.wordStart = true;
        i++;
        continue;
      }
    }
    authored();
    const arithmeticCommand =
      context.mode === "shell" && text.startsWith("((", i);
    context.wordStart = false;
    if (arithmeticCommand || text.startsWith("$((", i)) {
      push("arithmetic", ")", arithmeticCommand);
      push("arithmetic", ")");
      i += arithmeticCommand ? 2 : 3;
    } else if (text.startsWith("$(", i)) {
      push("shell", ")");
      i += 2;
    } else if (text.startsWith("${", i)) {
      push("parameter", "}");
      i += 2;
    } else if (context.mode !== "double" && text.startsWith("$'", i)) {
      push("ansi", "'");
      i += 2;
    } else if (context.mode !== "double" && c === "'") {
      push("single", "'");
      i++;
    } else if (c === '"') {
      push("double", '"');
      i++;
    } else if (c === "`") {
      push("shell", "`");
      i++;
    } else if (
      c === "(" &&
      (context.mode === "shell" || context.mode === "arithmetic")
    ) {
      push(context.mode, ")", context.mode === "shell" && text[i - 1] !== "=");
      i++;
    } else i++;
  }

  const cut = tail ?? text.length;
  for (const context of stack.reverse()) {
    const here = [...context.body, ...context.pending];
    if (here.length) {
      if (!(text.slice(0, cut) + closer).endsWith("\n")) closer += "\n";
      closer += here.map(({ delimiter }) => delimiter).join("\n");
      if (context.closer) closer += "\n";
    } else if ((context.comment || terminatorAtEnd) && context.closer) {
      closer += "\n";
    }
    terminatorAtEnd = false;
    closer += context.closer;
  }
  return closer || cut < text.length ? { cut, closer } : null;
}
