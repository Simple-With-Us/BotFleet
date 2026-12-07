import type { InstanceInfo, Message } from "@/state/store";
import { ProviderMark } from "./ProviderIcons";

export function DispatchedModelMark({
  message,
  instances,
  size,
  className,
}: {
  message: Pick<Message, "role" | "modelSelection">;
  instances: readonly InstanceInfo[];
  size: number;
  className?: string;
}) {
  const selection = message.modelSelection;
  if (message.role !== "bot" || !selection?.model?.trim() || !selection.instanceId?.trim()) return null;

  const instance = instances.find(({ instanceId }) => instanceId === selection.instanceId);
  const modelName = instance?.models?.options?.find(({ id }) => id === selection.model)?.label || selection.model;
  const engineName = instance?.displayName || instance?.driverKind;
  const label = `Dispatched Model · ${modelName}${engineName ? ` (${engineName})` : ""}`;

  return (
    <span className={className} role="img" aria-label={label} title={label}>
      <ProviderMark driverKind={instance?.driverKind ?? selection.instanceId} model={selection.model} size={size} />
    </span>
  );
}
