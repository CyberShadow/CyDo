import type { ItemStartedEvent } from "../protocol";

export const identityUser = (id: string): ItemStartedEvent => ({
  type: "item/started",
  item_type: "user_message",
  item_id: id,
  uuid: id,
  content: [{ type: "text", text: id }],
});

const receipt = {
  seq: 1,
  base: null,
  unconfirmedUserEvent: { ...identityUser("receipt"), pending: true },
  native_uuid: "receipt-native",
};

export function submissionIdentityCases(nonce: string) {
  return [
    ...(["browser_nonce", "correlation_id", "native_uuid"] as const).map(
      (field) => ({
        name: `receipt ${field}`,
        settles: field === "browser_nonce",
        frames: [{ ...receipt, [field]: nonce }],
      }),
    ),
    ...[false, true].flatMap((pending) =>
      (
        [
          "browser_nonce",
          "correlation_id",
          "uuid",
          "native_submission_uuid",
        ] as const
      ).map((field) => ({
        name: `${pending ? "pending echo" : "echo"} ${field}`,
        settles: field === "browser_nonce",
        frames: [
          {
            seq: 1,
            ...(pending ? {} : { base: null }),
            event: { ...identityUser("echo"), pending, [field]: nonce },
          },
        ],
      })),
    ),
    ...["steering", "turn_start", "removed", "cancelled"].flatMap(
      (consumed_as) =>
        (["uuid", "native_uuid", "correlation_id"] as const).map((field) => ({
          name: `${consumed_as} consumption ${field}`,
          settles: false,
          frames: [
            field === "correlation_id"
              ? { seq: 1, event: { ...identityUser("receipt"), pending: true } }
              : { ...receipt, browser_nonce: "receipt-owner" },
            {
              seq: 2,
              base: 1,
              event: {
                type: "user_message/consumed",
                uuid: "receipt",
                correlation_id: "receipt-owner",
                consumed_as,
                [field]: nonce,
              },
            },
          ],
        })),
    ),
    ...(["uuid", "merged_uuids"] as const).map((field) => ({
      name: `merge ${field}`,
      settles: false,
      frames: [
        {
          seq: 1,
          base: null,
          event: identityUser(field === "uuid" ? nonce : "receipt"),
        },
        {
          seq: 2,
          base: 1,
          event: {
            type: "user_message/merged",
            uuid: "receipt",
            merged_uuids: ["other-member"],
            [field]: field === "uuid" ? nonce : [nonce],
          },
        },
      ],
    })),
  ];
}
