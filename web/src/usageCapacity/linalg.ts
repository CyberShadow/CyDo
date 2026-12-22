/** Small dense linear algebra for the fit. Matrices are arrays of rows. */

export type Matrix = number[][];

export function zeros(rows: number, columns: number): Matrix {
  return Array.from({ length: rows }, () => new Array<number>(columns).fill(0));
}

export function dot(a: ArrayLike<number>, b: ArrayLike<number>): number {
  let sum = 0;
  for (let i = 0; i < a.length; i++) sum += a[i]! * b[i]!;
  return sum;
}

export function times(matrix: Matrix, vector: ArrayLike<number>): number[] {
  return matrix.map((row) => dot(row, vector));
}

/** Gaussian elimination with partial pivoting. */
export function solve(matrix: Matrix, vector: number[]): number[] {
  const n = vector.length;
  const rows = matrix.map((row, i) => [...row, vector[i]!]);
  for (let column = 0; column < n; column++) {
    let pivot = column;
    for (let i = column + 1; i < n; i++)
      if (Math.abs(rows[i]![column]!) > Math.abs(rows[pivot]![column]!))
        pivot = i;
    [rows[column], rows[pivot]] = [rows[pivot]!, rows[column]!];
    const top = rows[column]!;
    for (let i = column + 1; i < n; i++) {
      const row = rows[i]!;
      const factor = row[column]! / top[column]!;
      for (let j = column; j <= n; j++) row[j]! -= factor * top[j]!;
    }
  }
  const x = new Array<number>(n).fill(0);
  for (let i = n - 1; i >= 0; i--) {
    const row = rows[i]!;
    let sum = row[n]!;
    for (let j = i + 1; j < n; j++) sum -= row[j]! * x[j]!;
    x[i] = sum / row[i]!;
  }
  return x;
}

/**
 * Jacobi eigendecomposition of a symmetric matrix. Column k of `vectors`
 * belongs to `values[k]`.
 */
export function eigen(matrix: Matrix): { values: number[]; vectors: Matrix } {
  const n = matrix.length;
  const a = matrix.map((row) => [...row]);
  const v = zeros(n, n);
  for (let i = 0; i < n; i++) v[i]![i] = 1;
  for (let sweep = 0; sweep < 60; sweep++) {
    let rotated = false;
    for (let p = 0; p < n; p++)
      for (let q = p + 1; q < n; q++) {
        const apq = a[p]![q]!;
        const scale = Math.sqrt(Math.abs(a[p]![p]! * a[q]![q]!));
        if (Math.abs(apq) <= 1e-17 * scale) continue;
        rotated = true;
        const theta = (a[q]![q]! - a[p]![p]!) / (2 * apq);
        const t =
          (theta < 0 ? -1 : 1) /
          (Math.abs(theta) + Math.sqrt(theta * theta + 1));
        const c = 1 / Math.sqrt(t * t + 1);
        const s = t * c;
        for (const row of [...a, ...v]) {
          const x = row[p]!;
          const y = row[q]!;
          row[p] = c * x - s * y;
          row[q] = s * x + c * y;
        }
        const rowP = a[p]!;
        const rowQ = a[q]!;
        for (let j = 0; j < n; j++) {
          const x = rowP[j]!;
          const y = rowQ[j]!;
          rowP[j] = c * x - s * y;
          rowQ[j] = s * x + c * y;
        }
      }
    if (!rotated) break;
  }
  return { values: a.map((row, i) => row[i]!), vectors: v };
}

/**
 * Pseudo-inverse of a symmetric matrix. Eigenvalues below the relative cutoff
 * count as zero.
 */
export function pseudoInverse(matrix: Matrix): Matrix {
  const n = matrix.length;
  const { values, vectors: v } = eigen(matrix);
  const cutoff = 1e-15 * Math.max(0, ...values.map(Math.abs));
  const inverse = zeros(n, n);
  values.forEach((value, k) => {
    if (Math.abs(value) <= cutoff) return;
    for (let i = 0; i < n; i++)
      for (let j = 0; j < n; j++)
        inverse[i]![j]! += (v[i]![k]! * v[j]![k]!) / value;
  });
  return inverse;
}
