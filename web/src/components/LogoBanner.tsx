import bannerUrl from "/logo-banner.svg?inline";

export function LogoBanner({ class: className }: { class?: string }) {
  return <img class={className ?? "logo-banner"} src={bannerUrl} alt="CyDo" />;
}
