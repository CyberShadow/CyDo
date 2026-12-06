// A persistent compressed binary trie. Each UTF-16 code unit occupies 17 bits
// so zero can mark the end of a string. Updates copy only one path.
type Submission = {
  readonly nonce: string;
  readonly receipt: boolean;
};

type Branch = {
  readonly bit: number;
  readonly branches: readonly [StoredSubmissions, StoredSubmissions];
};

export type StoredSubmissions = Submission | Branch;

function branchFor(key: string, bit: number): 0 | 1 {
  const unit = key.charCodeAt(Math.floor(bit / 17)) + 1;
  return ((unit >>> (16 - (bit % 17))) & 1) === 0 ? 0 : 1;
}

function leafFor(root: StoredSubmissions, key: string): Submission {
  let node = root;
  while ("bit" in node) node = node.branches[branchFor(key, node.bit)];
  return node;
}

export function hasStoredSubmission(
  root: StoredSubmissions | undefined,
  nonce: string,
): boolean {
  return root !== undefined && leafFor(root, nonce).nonce === nonce;
}

export function recordStoredSubmission(
  root: StoredSubmissions | undefined,
  nonce: string,
  kind: "receipt" | "echo",
): StoredSubmissions {
  if (!nonce.length) throw new Error("Invalid browser_nonce");
  const receipt = kind === "receipt";
  const entry = { nonce, receipt };
  if (root === undefined) return entry;
  const leaf = leafFor(root, nonce);
  const known = leaf.nonce === nonce;
  if (known && !receipt) return root;
  if (known && leaf.receipt)
    throw new Error(`Duplicate user receipt for browser nonce ${nonce}`);

  let bit = Infinity;
  if (!known) {
    let index = 0;
    while (leaf.nonce.charCodeAt(index) === nonce.charCodeAt(index)) index++;
    const left = (leaf.nonce.charCodeAt(index) + 1) | 0;
    const right = (nonce.charCodeAt(index) + 1) | 0;
    bit = index * 17 + Math.clz32(left ^ right) - 15;
  }

  const path: { branch: Branch; side: 0 | 1 }[] = [];
  let node = root;
  while ("bit" in node && node.bit < bit) {
    const side = branchFor(nonce, node.bit);
    path.push({ branch: node, side });
    node = node.branches[side];
  }
  let updated: StoredSubmissions = known
    ? entry
    : { bit, branches: branchFor(nonce, bit) ? [node, entry] : [entry, node] };
  for (let i = path.length - 1; i >= 0; i--) {
    const { branch, side } = path[i]!;
    updated = {
      bit: branch.bit,
      branches: side
        ? [branch.branches[0], updated]
        : [updated, branch.branches[1]],
    };
  }
  return updated;
}
