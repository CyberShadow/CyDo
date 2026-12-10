import AttentionSharedWorker from "./attentionWorker?sharedworker";
import serviceUrl from "./serviceWorker?worker&url";

let startup: Promise<ServiceWorkerRegistration | undefined> | undefined;

export async function startNotificationWorkers(
  path: string,
  signedOut: boolean,
) {
  const registration = await (startup ??= start().catch((error: unknown) => {
    console.error("[CyDo] notification startup failed", error);
    return undefined;
  }));
  if (!registration) return;
  const worker = registration.active!;
  if (signedOut) worker.postMessage({ type: "signed-out" });
  worker.postMessage({ type: "route", path });
}

async function start() {
  if (!("serviceWorker" in navigator) || typeof SharedWorker === "undefined") {
    const missing = !("serviceWorker" in navigator)
      ? "navigator.serviceWorker"
      : "SharedWorker";
    console.warn(`[CyDo] notifications unavailable: missing ${missing}`);
    return;
  }
  const registration = await navigator.serviceWorker.register(serviceUrl, {
    type: import.meta.env.DEV ? "module" : "classic",
  });
  const absoluteUrl = new URL(serviceUrl, location.href).href;
  await waitForActiveWorker(registration, absoluteUrl);

  const worker = new AttentionSharedWorker({ name: "cydo-notifications" });
  worker.onerror = (error) => {
    console.error("[CyDo] SharedWorker error", error);
  };
  worker.port.start();

  const reportFocus = () => {
    registration.active!.postMessage({ type: "focused" });
  };
  window.addEventListener("focus", reportFocus);
  if (document.hasFocus()) reportFocus();
  return registration;
}

async function waitForActiveWorker(
  registration: ServiceWorkerRegistration,
  url: string,
) {
  if (registration.active?.scriptURL === url) return;
  const candidate = [registration.installing, registration.waiting].find(
    (worker) => worker?.scriptURL === url,
  );
  if (!candidate) throw new Error("Notification Service Worker was superseded");

  await new Promise<void>((resolve, reject) => {
    const check = () => {
      if (registration.active?.scriptURL === url) {
        candidate.removeEventListener("statechange", check);
        resolve();
      } else if (candidate.state === "redundant") {
        candidate.removeEventListener("statechange", check);
        reject(new Error("Notification Service Worker was superseded"));
      }
    };
    candidate.addEventListener("statechange", check);
    check();
  });
}
