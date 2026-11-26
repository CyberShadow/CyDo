import nodeTypes from "../../node_modules/tree-sitter-python/src/node-types.json";

type NodeKind = { type: string; named: boolean };
type Slot = {
  required: boolean;
  multiple: boolean;
  types: readonly NodeKind[];
};
type GrammarNode = NodeKind & {
  fields?: Readonly<Record<string, Slot>>;
  children?: Slot;
  subtypes?: readonly NodeKind[];
};

type GrammarShape = {
  node: string;
  named: boolean;
  field: string | null;
  child: NodeKind | null;
  multiple: boolean;
};
const nodes = nodeTypes as readonly GrammarNode[];
const key = ({ type, named }: NodeKind) => JSON.stringify([type, named]);
const kinds = new Map(nodes.map((node) => [key(node), node]));

function concrete(kind: NodeKind): readonly NodeKind[] {
  const subtypes = kinds.get(key(kind))?.subtypes;
  return subtypes === undefined ? [kind] : subtypes.flatMap(concrete);
}

function fields(node: GrammarNode) {
  return [
    ...Object.entries(node.fields ?? {}),
    ...(node.children === undefined ? [] : [["", node.children] as const]),
  ];
}

const slots = new Map(
  nodes
    .filter((node) => node.named)
    .map((node) => [
      node.type,
      new Map(
        fields(node).map(([name, slot]) => [
          name,
          new Set(slot.types.flatMap(concrete).map(key)),
        ]),
      ),
    ]),
);

export function supportsPythonField(
  node: string,
  field: string,
  child: NodeKind,
): boolean {
  return slots.get(node)?.get(field)?.has(key(child)) ?? false;
}

export function* pythonGrammarShapes(): Generator<GrammarShape> {
  for (const node of nodes) {
    yield {
      node: node.type,
      named: node.named,
      field: null,
      child: null,
      multiple: false,
    };
    for (const [field, slot] of fields(node)) {
      if (!slot.required)
        yield {
          node: node.type,
          named: node.named,
          field,
          child: null,
          multiple: slot.multiple,
        };
      const unique = new Map(
        slot.types.flatMap(concrete).map((child) => [key(child), child]),
      );
      for (const child of unique.values())
        yield {
          node: node.type,
          named: node.named,
          field,
          child,
          multiple: slot.multiple,
        };
    }
  }
}

export function classifyPythonShape(
  treatments: Readonly<Record<string, string>>,
  shape: GrammarShape,
): string {
  if (!kinds.has(key({ type: shape.node, named: shape.named })))
    return "unsupported";
  if (
    shape.field !== null &&
    shape.child !== null &&
    !supportsPythonField(shape.node, shape.field, shape.child)
  )
    return "unsupported";
  return Object.hasOwn(treatments, shape.node)
    ? treatments[shape.node]!
    : "unsupported";
}
