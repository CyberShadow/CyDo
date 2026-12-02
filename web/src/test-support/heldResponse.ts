import { actStep } from "./preactAct";

export function heldResponse(response: Response) {
  let release!: (response: Response) => void;
  const pending = new Promise<Response>((resolve) => {
    release = resolve;
  });

  return {
    pending,
    deliver: () =>
      actStep(() => {
        release(response);
      }),
  };
}
