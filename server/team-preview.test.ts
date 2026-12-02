import { describe, expect, it } from "vitest";

import { parseBotPackage, renderBotPackageMarkdown } from "./bot-package.ts";
import { previewTeamDocument } from "./team-preview.ts";

const validPackage = {
  format: "botfleet.package",
  version: 1,
  package: {
    id: "research-desk",
    release: "1.0.0",
    name: "Research Desk",
    tagline: "Turn a question into a sourced brief.",
    summary: "A small research team.",
    category: "Research",
    author: { name: "BotFleet" },
    license: "MIT",
    outcomes: ["Produce a sourced brief."],
    setupMinutes: 3,
    requirements: {
      apps: [{ slug: "notion", label: "Notion", reason: "Keeps the brief.", optional: true }],
      capabilities: [],
    },
    agents: [
      {
        key: "lead",
        name: "Ada",
        title: "Research Lead",
        description: "Own the brief.",
        appearance: { color: "purple" },
        playbooks: ["source-check"],
      },
      {
        key: "reader",
        name: "Ivo",
        title: "",
        description: "",
        appearance: { color: "cyan" },
        playbooks: [],
      },
    ],
    chiefOfStaff: "lead",
    rooms: [
      {
        key: "desk",
        name: "Research Desk",
        members: ["lead"],
        bulletin: "Cite sources.",
        defaultResponder: { kind: "agent", agent: "lead" },
      },
    ],
    routines: [
      {
        key: "daily-brief",
        name: "Daily brief",
        agent: "lead",
        prompt: "Write the brief.",
        runOn: "bot",
        schedule: { type: "daily", time: "08:00", weekdays: [1, 2, 3, 4, 5] },
        durationMinutes: 30,
        enabledAfterInstall: false,
      },
    ],
    playbooks: [
      {
        key: "source-check",
        name: "Source Check",
        summary: "Verify sources.",
        triggers: ["research brief"],
        instructions: "Separate facts from inference.",
      },
    ],
  },
};

describe("the team preview", () => {
  it("describes a package exactly as the import would take it", () => {
    expect(previewTeamDocument(validPackage)).toEqual({
      kind: "package",
      name: "Research Desk",
      description: "A small research team.",
      members: [
        { name: "Ada", title: "Research Lead" },
        { name: "Ivo", title: "" },
      ],
      chiefOfStaff: "Ada",
      rooms: 1,
      playbooks: 1,
      routines: 1,
      apps: [{ label: "Notion", optional: true }],
    });
  });

  it("describes the Markdown blueprint the export route saves", () => {
    // The file File > Export Bots... writes is the package as Markdown, and
    // that file is the one the window has to preview.
    const markdown = renderBotPackageMarkdown(parseBotPackage(validPackage));
    expect(previewTeamDocument(markdown)).toEqual(previewTeamDocument(validPackage));
  });

  it("describes a legacy team file, which carries no rooms, playbooks or routines", () => {
    const manifest = {
      format: "botfleet.team",
      version: 2,
      team: {
        name: "Field Team",
        description: "The people on the job.",
        members: [
          { key: "mira", name: "Mira", title: "Project Lead", appearance: { color: "purple" } },
          { key: "scout", name: "Scout", title: "Researcher", appearance: { color: "cyan" } },
        ],
      },
    };
    expect(previewTeamDocument(manifest)).toEqual({
      kind: "team",
      name: "Field Team",
      description: "The people on the job.",
      members: [
        { name: "Mira", title: "Project Lead" },
        { name: "Scout", title: "Researcher" },
      ],
      rooms: 0,
      playbooks: 0,
      routines: 0,
      apps: [],
    });
  });

  it("does not preview a room from an older file the importer ignores", () => {
    const legacy = {
      format: "botfleet.team",
      version: 1,
      team: {
        name: "Field Team",
        members: [{ key: "lead", name: "Ada", appearance: { color: "purple" } }],
        room: { name: "Old Room", defaultResponder: { kind: "everyone" } },
      },
    };
    expect(previewTeamDocument(legacy).rooms).toBe(0);
  });

  it("refuses a file that is not a team, with the harness's own words", () => {
    // The same sentences the import route answers with, because it is the
    // same parser:  a file the harness would refuse is refused here too.
    expect(() => previewTeamDocument({ nope: true })).toThrow("Team file version is not supported");
    expect(() => previewTeamDocument("not a blueprint")).toThrow(/expected object/i);
  });

  it("refuses a package the import would refuse", () => {
    // A package that names a bot which is not there is refused by the
    // parser, so the preview refuses it too rather than describing a team
    // the import would never make.
    const broken = structuredClone(validPackage);
    broken.package.agents[0].playbooks = ["missing-playbook"];
    expect(() => previewTeamDocument(broken)).toThrow(/unknown playbook/i);
  });
});
