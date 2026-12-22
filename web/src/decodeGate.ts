/**
 * Whether what the page shows first is still due: the replay tasks_resume
 * pushed for the focused task, or without one the top-level tasks.
 */
export type FirstViewOutstanding = () => boolean;

/**
 * Holds back the decode of the whole cached catalog while the first view is on
 * its way to the screen, so that decoding does not take the main thread from
 * it. That view is the focused transcript, or without a focused task the
 * sidebar's top-level tasks. While the page is still on it, the decode waits
 * while it is outstanding and then, in a visible page, until it has painted. It
 * starts at once without a pushed replay for a focused task, and when the page
 * shows anything else.
 *
 * `check` must run whenever one of these can have changed.
 */
export class DecodeGate {
  readonly open: Promise<void>;
  private resolve!: () => void;
  /** Undefined until tasks_resume says what is shown first. */
  private outstanding: FirstViewOutstanding | null | undefined;
  private paint: "unasked" | "asked" | "done" = "unasked";

  constructor(
    private readonly focusTid: number,
    /** Zero while no task is shown. */
    private readonly shownTid: () => number,
  ) {
    this.open = new Promise((resolve) => {
      this.resolve = resolve;
    });
  }

  resumed(outstanding: FirstViewOutstanding | null) {
    this.outstanding = outstanding;
    this.check();
  }

  check() {
    const outstanding = this.outstanding;
    if (outstanding === undefined) return;
    if (outstanding && this.shownTid() === this.focusTid) {
      if (outstanding()) return;
      // Animation frames do not run in a hidden page.
      if (!document.hidden && this.paint !== "done") {
        this.awaitPaint();
        return;
      }
    }
    this.resolve();
  }

  private awaitPaint() {
    if (this.paint === "asked") return;
    this.paint = "asked";
    // The first callback precedes the frame's paint, the second follows it.
    requestAnimationFrame(() =>
      requestAnimationFrame(() => {
        this.paint = "done";
        this.check();
      }),
    );
  }
}
