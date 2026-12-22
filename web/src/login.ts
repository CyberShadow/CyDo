{
  const marker = "cydo-login-continuation";
  const page = document.documentElement;
  const checkOnLoad =
    !page.hasAttribute("data-login-error") && !sessionStorage.getItem(marker);

  if (checkOnLoad) page.classList.add("login-checking");

  document.addEventListener("DOMContentLoaded", () => {
    const password = document.querySelector<HTMLInputElement>("#password");
    let submitted = false;
    let latestCheck: AbortController | undefined;

    document.querySelector("form")?.addEventListener("submit", () => {
      submitted = true;
    });

    const canContinue = () =>
      !submitted && !password?.value && !sessionStorage.getItem(marker);

    async function check(loading: boolean) {
      if (!canContinue()) {
        if (loading) page.classList.remove("login-checking");
        return;
      }

      const controller = new AbortController();
      latestCheck = controller;
      const timeout = setTimeout(() => {
        controller.abort();
      }, 3000);
      let status: number | undefined;
      try {
        const response = await fetch("/_/auth/status", {
          cache: "no-store",
          signal: controller.signal,
        });
        status = response.status;
      } catch {
        // A failed check leaves the sign-in form available.
      } finally {
        clearTimeout(timeout);
      }

      if (controller === latestCheck && status === 204 && canContinue()) {
        sessionStorage.setItem(marker, "1");
        location.replace(page.dataset.next!);
      } else if (loading && !sessionStorage.getItem(marker)) {
        page.classList.remove("login-checking");
        password?.focus();
      }
    }

    if (checkOnLoad) void check(true);
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible") void check(false);
    });
  });
}
