import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { InstanceInfo, Message } from "@/state/store";
import { DispatchedModelMark } from "./DispatchedModelMark";

const instance: InstanceInfo = {
  instanceId: "studio",
  driverKind: "claude",
  displayName: "Studio",
  snapshot: { state: "available" },
  models: {
    default: "claude-opus",
    options: [
      { id: "claude-sonnet", label: "Claude Sonnet" },
      { id: "claude-opus", label: "Claude Opus" },
    ],
  },
};

const reply = {
  role: "bot",
  modelSelection: { instanceId: "studio", model: "claude-sonnet" },
} satisfies Pick<Message, "role" | "modelSelection">;

describe("DispatchedModelMark", () => {
  it("labels the saved choice for sighted and screen-reader users even after the default changes", () => {
    const markup = renderToStaticMarkup(<DispatchedModelMark message={reply} instances={[instance]} size={12} />);
    const label = "Dispatched Model · Claude Sonnet (Studio)";
    expect(markup).toContain('role="img"');
    expect(markup).toContain(`aria-label="${label}"`);
    expect(markup).toContain(`title="${label}"`);
    expect(markup).not.toContain("Claude Opus");
  });

  it("keeps the saved model ID when its engine has been removed", () => {
    const markup = renderToStaticMarkup(<DispatchedModelMark message={reply} instances={[]} size={16} />);
    expect(markup).toContain('title="Dispatched Model · claude-sonnet"');
  });

  it("omits the mark for old replies without dispatch evidence and for human or system messages", () => {
    for (const message of [
      { role: "bot" },
      { ...reply, modelSelection: { ...reply.modelSelection, model: "" } },
      { ...reply, role: "user" },
      { ...reply, role: "system" },
    ] satisfies Array<Pick<Message, "role" | "modelSelection">>) {
      expect(renderToStaticMarkup(<DispatchedModelMark message={message} instances={[instance]} size={12} />)).toBe("");
    }
  });
});
