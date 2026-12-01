import { describe, expect, it } from "vitest";

import { createBotPackageExport } from "./package-export.ts";
import type { BotRecord, InstalledPlaybook } from "./store.ts";

describe("package export", () => {
  it("keeps collaboration structure while excluding runtime authority and state", () => {
    const exported = createBotPackageExport({
      name: "Launch Crew",
      authorName: "Mira",
      bots: [
        {
          id: "private-id",
          threadId: "private-thread",
          name: "Lead",
          title: "Chief",
          description: "Coordinates",
          notifications: true,
          color: "purple",
          unread: false,
          modelSelection: { instanceId: "private-engine", model: "secret-model", effort: "medium" },
          resumeCursors: { provider: "secret-session" },
          chiefOfStaff: true,
          composio: true,
          cwd: "/private/path",
          autoApprove: true,
          alwaysAllow: ["everything"],
          installedPackage: {
            id: "source",
            name: "Source",
            release: "1.0.0",
            requiredApps: [{ slug: "github", label: "GitHub", reason: "Read repositories.", optional: true }],
          },
          playbooks: [{ key: "launch", name: "Launch", summary: "Ship", triggers: ["launch plan"], instructions: "Verify the release." }],
          createdAt: 1,
        },
      ],
      groups: [{
        id: "private-room-id",
        threadId: "private-room-thread",
        name: "Launch Room",
        memberIds: ["private-id"],
        defaultResponder: { kind: "member", botId: "private-id" },
        bulletin: "Ship carefully.",
        unread: false,
        createdAt: 1,
      }],
      routines: [{
        id: "private-routine-id",
        name: "Release check",
        prompt: "Verify release readiness.",
        botId: "private-id",
        runOn: "bot",
        enabled: true,
        schedule: { type: "daily", time: "09:00", weekdays: [1], timeZone: "America/Chicago" },
        scheduleTimeZoneSource: "stored",
        durationMinutes: 30,
        nextRunAt: 123,
        createdAt: 1,
        updatedAt: 1,
      }, {
        id: "legacy-routine-id",
        name: "Legacy local check",
        prompt: "Check in the recipient's local timezone.",
        botId: "private-id",
        runOn: "bot",
        enabled: true,
        schedule: { type: "daily", time: "10:00", weekdays: [2], timeZone: "Europe/Athens" },
        scheduleTimeZoneSource: "host",
        durationMinutes: 30,
        nextRunAt: 456,
        createdAt: 1,
        updatedAt: 1,
      }],
    });

    expect(exported).toMatchObject({
      format: "botfleet.package",
      package: {
        chiefOfStaff: "lead",
        requirements: { apps: [{ slug: "github" }] },
        rooms: [{ members: ["lead"], defaultResponder: { kind: "agent", agent: "lead" } }],
        routines: [
          { agent: "lead", enabledAfterInstall: false },
          { agent: "lead", enabledAfterInstall: false },
        ],
        playbooks: [{ key: "launch" }],
      },
    });
    expect(JSON.stringify(exported)).not.toMatch(/private-id|private-thread|private-engine|secret-model|secret-session|private\/path|autoApprove|alwaysAllow|nextRunAt/);
    expect(exported.package.routines?.[0].schedule).toMatchObject({ timeZone: "America/Chicago" });
    expect(exported.package.routines?.[1].schedule).toEqual({ type: "daily", time: "10:00", weekdays: [2] });
  });

  it("shares one identical playbook definition across multiple bots", () => {
    const sharedPlaybook = {
      key: "qualify",
      name: "Qualify",
      summary: "Check fit",
      triggers: ["qualify lead"],
      instructions: "Check the lead against the stated criteria.",
    };
    const bot = (id: string, name: string): BotRecord => ({
      id,
      threadId: `thread-${id}`,
      name,
      title: "Researcher",
      description: "Researches leads",
      notifications: true,
      color: "green" as const,
      unread: false,
      modelSelection: { instanceId: "engine", model: "model", effort: "medium" },
      resumeCursors: {},
      playbooks: [sharedPlaybook],
      createdAt: 1,
    });

    const exported = createBotPackageExport({
      name: "Lead Crew",
      bots: [bot("one", "Scout"), bot("two", "Reviewer")],
      groups: [],
      routines: [],
    });

    expect(exported.package.playbooks).toHaveLength(1);
    expect(exported.package.agents.map((agent) => agent.playbooks)).toEqual([
      ["qualify"],
      ["qualify"],
    ]);
  });

  it("exports a shared playbook once even when its stored key is not portable", () => {
    const sharedPlaybook = {
      key: "My Playbook",
      name: "My Playbook",
      summary: "Ship",
      triggers: ["ship"],
      instructions: "Ship it.",
    };
    // The same stored key with other text:  this bot gets its own
    // definition.
    const otherPlaybook = {
      key: "My Playbook",
      name: "My Playbook",
      summary: "Check",
      triggers: ["check"],
      instructions: "Check it.",
    };
    const ownPlaybook = {
      key: "Review Notes",
      name: "Review Notes",
      summary: "Note",
      triggers: ["note"],
      instructions: "Note it.",
    };
    const bot = (id: string, name: string, playbooks: InstalledPlaybook[]): BotRecord => ({
      id,
      threadId: `thread-${id}`,
      name,
      title: "Worker",
      description: "Works",
      notifications: true,
      color: "green" as const,
      unread: false,
      modelSelection: { instanceId: "engine", model: "model", effort: "medium" },
      resumeCursors: {},
      playbooks,
      createdAt: 1,
    });

    const exported = createBotPackageExport({
      name: "Ship Crew",
      bots: [
        bot("one", "Scout", [sharedPlaybook]),
        bot("two", "Reviewer", [otherPlaybook, ownPlaybook]),
        bot("three", "Auditor", [sharedPlaybook]),
      ],
      groups: [],
      routines: [],
    });

    // One definition for the playbook the first and third bots share,
    // under the portable key;  one for the second bot's own text under the
    // same stored key;  and one for the playbook only the second bot has.
    expect(exported.package.playbooks).toHaveLength(3);
    expect(exported.package.playbooks?.map((playbook) => playbook.key)).toEqual([
      "my-playbook",
      "reviewer-my-playbook",
      "review-notes",
    ]);
    expect(exported.package.agents.map((agent) => agent.playbooks)).toEqual([
      ["my-playbook"],
      ["reviewer-my-playbook", "review-notes"],
      ["my-playbook"],
    ]);
  });
});
