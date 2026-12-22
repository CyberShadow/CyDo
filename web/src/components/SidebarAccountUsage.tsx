import { createContext } from "preact";
import { useContext, useState } from "preact/hooks";
import type { AgentUsageMessage, UiConfig } from "../protocol";
import { parseTaskId } from "../routing";
import { taskUsageAgent, taskUsageModel } from "../taskProjections";
import { useTidProjection } from "../useTaskStore";
import { AccountUsage } from "./AccountUsage";
import { UsageHistory } from "./UsageHistory";

export const AgentUsageContext = createContext<
  Readonly<Record<string, AgentUsageMessage>>
>({});

export function SidebarAccountUsage({
  activeTaskId,
  ui,
}: {
  activeTaskId: string | null;
  ui?: UiConfig;
}) {
  const agentUsage = useContext(AgentUsageContext);
  const [historyAccount, setHistoryAccount] = useState<string>();
  const usageAgent = useTidProjection(
    parseTaskId(activeTaskId),
    taskUsageAgent,
  );
  const usageModel = useTidProjection(
    parseTaskId(activeTaskId),
    taskUsageModel,
  );
  const usage = usageAgent ? agentUsage[usageAgent] : undefined;
  return (
    <>
      <AccountUsage
        accountUsage={usage}
        usageModel={usageModel ?? ""}
        ui={ui}
        onOpenHistory={setHistoryAccount}
      />
      {historyAccount !== undefined && (
        <UsageHistory
          initialAccount={historyAccount}
          live={agentUsage}
          onClose={() => {
            setHistoryAccount(undefined);
          }}
        />
      )}
    </>
  );
}
