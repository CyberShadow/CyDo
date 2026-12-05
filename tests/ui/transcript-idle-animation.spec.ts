import {
  activeStatusBand,
  assistantText,
  enterSession,
  expect,
  sendMessage,
  test,
} from "./fixtures";

test("idle transcript status band has no running animations", async ({
  page,
}) => {
  await enterSession(page);
  await sendMessage(page, 'Please reply with "idle transcript"');
  await expect(assistantText(page, "idle transcript")).toBeVisible();

  const band = activeStatusBand(page);
  await expect(band).toHaveAttribute("data-status", "idle");

  // Wait for the working-to-idle fade before looking for animations that
  // keep running indefinitely after the transcript has settled.
  await band.evaluate(async (element) => {
    const transitions = element
      .getAnimations({ subtree: true })
      .filter((animation) => animation instanceof CSSTransition);
    await Promise.allSettled(
      transitions.map((animation) => animation.finished),
    );
  });
  const running = await band.evaluate((element) =>
    element
      .getAnimations({ subtree: true })
      .filter((animation) => animation.playState === "running")
      .map((animation) =>
        animation instanceof CSSAnimation ? animation.animationName : "unnamed",
      ),
  );
  expect(running).toEqual([]);
});
