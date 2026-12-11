// Copy rules the UI is expected to hold to, checked against the source rather
// than a rendered screen: both are one-word-at-a-time regressions that no
// behavioural test would ever notice.
//
//  1. One nomenclature.  A user of this app has Bots, never "agents" — the
//     word only survives where it names something outside the app's own
//     vocabulary (a browser user agent, an ssh-agent, a driver kind, a host
//     name, another vendor's product).
//  2. Title Case for the things a user clicks or that name a region.  This
//     locks the surfaces that had drifted, so a later edit that reintroduces
//     "Working folder" next to "Working Folder" fails here instead of
//     shipping.
import { readFileSync, readdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { describe, expect, it } from "vitest";

const SRC = join(dirname(fileURLToPath(import.meta.url)), "..");

function sourceFiles(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return sourceFiles(path);
    if (!/\.tsx?$/.test(entry.name) || entry.name.endsWith(".test.ts")) return [];
    return [path];
  });
}

const FILES = sourceFiles(SRC).map((path) => ({
  path,
  rel: path.slice(SRC.length + 1).replaceAll("\\", "/"),
  text: readFileSync(path, "utf8"),
}));

/** JSX text nodes plus the three attributes that reach a person: a tooltip,
 * a screen-reader name, and the grey text inside an empty field.  String
 * literals inside a JSX expression ({"..."}) reach a person the same way,
 * so they are scanned too. */
function userFacingStrings(text: string): string[] {
  const found: string[] = [];
  for (const match of text.matchAll(/(?:title|aria-label|placeholder)="([^"]+)"/g)) found.push(match[1]!);
  for (const match of text.matchAll(/>\s*([A-Za-z][^<>{}\n]{1,120}?)\s*</g)) found.push(match[1]!);
  for (const match of text.matchAll(/\{"([^"{}]{2,200})"\}/g)) found.push(match[1]!);
  return found;
}

/** Where "agent" is still the accurate word: it is not the app's concept. */
const AGENT_ALLOWED = [
  "agents.botfleet.app", // a host name the user types back in
  "agent-memory", // an example Qdrant collection id, not a label
  "fleet-agents", // the live recall collection id, not a product noun
  "SSH config and agent", // ssh-agent, a thing the operating system runs
];

describe("one nomenclature: Bot, never Agent", () => {
  it("keeps 'agent' out of every user-facing string", () => {
    const offenders: string[] = [];
    for (const { path, text } of FILES) {
      for (const value of userFacingStrings(text)) {
        if (!/\bagents?\b/i.test(value)) continue;
        if (AGENT_ALLOWED.some((allowed) => value.includes(allowed))) continue;
        offenders.push(`${path.slice(SRC.length + 1).replaceAll("\\", "/")}: ${value}`);
      }
    }
    expect(offenders).toEqual([]);
  });
});

describe("Title Case for controls and headings", () => {
  // Each entry is a label a user clicks or that names a region, with the
  // sentence-case spelling it must never drift back to.
  const LABELS: Array<[file: string, wrong: string, right: string]> = [
    ["components/ChatView.tsx", ">Working folder<", ">Working Folder<"],
    ["components/ChatView.tsx", ">Session usage<", ">Session Usage<"],
    ["components/ChatView.tsx", "Bot's computer", "Bot's Computer"],
    ["components/ChatView.tsx", "Agent profile & settings", "Bot Profile &amp; Settings"],
    ["components/SettingsPanel.tsx", ">Agent profile<", ">Bot Profile<"],
    ["components/SettingsPanel.tsx", ">Working folder<", ">Working Folder<"],
    ["components/SettingsPanel.tsx", ">Auto mode<", ">Auto Mode<"],
    ["components/QdrantRagConnection.tsx", "Agent RAG", "Bot RAG &amp; Shared Memory"],
    ["components/TeamMapPage.tsx", ">Agent handoffs<", ">Bot Handoffs<"],
    ["components/RoutinesPage.tsx", "Tasks &amp; routines", "Tasks &amp; Routines"],
    ["components/Sidebar.tsx", ">Archived bots<", ">Archived Bots<"],
    ["components/SettingsModal.tsx", 'title="Usage analytics"', 'title="Usage Analytics"'],
    ["components/SettingsNav.tsx", 'label: "Remote access"', 'label: "Remote"'],
    ["components/UsageSection.tsx", "Test connection", "Test Connection"],
    ["components/FleetModelsSection.tsx", "Set default", "Set Default"],
    ["components/FleetModelsSection.tsx", "Add fallback", "Add Fallback"],
    ["components/FleetModelsSection.tsx", "Apply to all bots", "Apply to All Bots"],
  ];

  for (const [file, wrong, right] of LABELS) {
    it(`${file} uses "${right}"`, () => {
      const source = FILES.find((entry) => entry.rel === file || entry.rel.endsWith(`/${file}`));
      expect(source, `${file} is missing`).toBeDefined();
      expect(source!.text).toContain(right);
      expect(source!.text).not.toContain(wrong);
    });
  }
});

describe("Settings Models layout", () => {
  it("grows the Settings dialog so the capability table and fleet rows fit with user resizability", () => {
    const settings = FILES.find((entry) => entry.rel === "components/SettingsModal.tsx");
    expect(settings, "SettingsModal.tsx is missing").toBeDefined();
    expect(settings!.text).toContain("DEFAULT_SETTINGS_MODAL_WIDTH_PX = 1292");
    expect(settings!.text).toContain("DEFAULT_SETTINGS_MODAL_HEIGHT_PX = 976");
    expect(settings!.text).toContain("saveSettingsModalSize");
    expect(settings!.text).not.toContain("h-[min(720px,calc(100dvh-3rem))]");
    expect(settings!.text).not.toContain("h-[560px]");
    expect(settings!.text).not.toContain("max-w-[860px]");
  });

  it("wraps fleet model pills so Primary, fallbacks, and Add Fallback do not overlap", () => {
    const models = FILES.find((entry) => entry.rel === "components/FleetModelsSection.tsx");
    const picker = FILES.find((entry) => entry.rel === "components/ModelPicker.tsx");
    expect(models, "FleetModelsSection.tsx is missing").toBeDefined();
    expect(picker, "ModelPicker.tsx is missing").toBeDefined();
    expect(models!.text).toContain("flex-wrap");
    expect(models!.text).toContain("Add Fallback");
    expect(models!.text).toContain("flex-[1_1_16rem]");
    expect(models!.text).not.toContain("grid-cols-[minmax(0,1.1fr)");
    expect(models!.text).not.toContain("&nbsp;");
    // Settings stacks the picker: label on its own line, trigger full width
    // beneath it. The row layout this replaced squeezed the label and its
    // subtitle into a narrow column beside the trigger, so "Primary Model"
    // wrapped to two lines and the subtitle broke into a five-word ribbon at
    // every desktop width. Assert the STACK, not the old className string, so
    // the guard survives a restyle of either half.
    expect(picker!.text).toContain("flex flex-col gap-3");
    expect(picker!.text).toContain('contained ? "w-full min-w-0 justify-between');
    expect(picker!.text).not.toContain('flex items-center justify-between gap-4');
    // picking a new primary keeps the bot's fallback chain: the picker commits
    // pickedSelection, which builds on selectionForPick and copies the
    // fallbacks across. The behavior itself is covered in model-pick.test.ts
    // (pickedSelection "keeps the chain"); these only pin that the picker
    // still goes through it.
    const pick = FILES.find((entry) => entry.rel === "lib/model-pick.ts");
    expect(pick, "model-pick.ts is missing").toBeDefined();
    expect(picker!.text).toContain("pickedSelection(selection, instance, model, latest)");
    expect(pick!.text).toContain("...selectionForPick(current, instance, model)");
    expect(pick!.text).toContain("if (current.fallbacks?.length) next.fallbacks = current.fallbacks");
  });

  it("seeds Add Fallback through slotFromPick so a floating primary's class carries over", () => {
    for (const rel of ["components/FleetModelsSection.tsx", "components/BotFallbackModels.tsx"]) {
      const file = FILES.find((entry) => entry.rel === rel);
      expect(file, `${rel} is missing`).toBeDefined();
      expect(file!.text).toContain("slotFromPick(bot.modelSelection)");
      expect(file!.text).not.toMatch(/\{ instanceId: bot\.modelSelection\.instanceId, model: bot\.modelSelection\.model \}/);
    }
  });

  it("stacks iOS primary and fallback pickers on their own rows", () => {
    const swift = readFileSync(join(SRC, "../ios/App/AgentProfileView.swift"), "utf8");
    expect(swift).toContain('Section("Primary Model")');
    expect(swift).toContain('Section("Fallback \\(index + 1)")');
    expect(swift).toContain(".pickerStyle(.navigationLink)");
    expect(swift).toContain('Button("Add Fallback"');
    expect(swift).not.toContain("Add fallback model");
    expect(swift).not.toContain("VStack(alignment: .leading, spacing: 6)");
  });
});

describe("Bot Chats sidebar section appears once", () => {
  it("Sidebar.tsx renders BOT_CHATS_SECTION SectionDivider exactly once", () => {
    const source = FILES.find((entry) => entry.rel === "components/Sidebar.tsx" || entry.rel.endsWith("/components/Sidebar.tsx"));
    expect(source, "components/Sidebar.tsx is missing").toBeDefined();
    // name={BOT_CHATS_SECTION} is the SectionDivider prop — duplicate section = duplicate divider.
    const matches = source!.text.match(/name=\{BOT_CHATS_SECTION\}/g) ?? [];
    expect(matches).toHaveLength(1);
  });
});

describe("sentence gap outside chat", () => {
  // Chat bubbles and <pre> panes use whitespace-pre-wrap, so two ASCII
  // spaces survive there.  Everywhere else the default white-space:normal
  // collapses them, and styles.css sets no white-space of its own.  A CSS
  // change cannot turn the single ASCII space these strings ship with into
  // the sentence gap.  The gap that still renders is NBSP + space, written
  // {"\u00a0 "} in JSX children.  A quoted attribute does not decode \u,
  // so attribute copy uses the same marker inside a JS expression: ={"...\u00a0 ..."}.
  // Assert that marker is present.  A negative-only rule
  // (not.toMatch(/[a-z0-9)]\. {1,2}[A-Z]/)) stays green when the gap is
  // deleted outright, which is how #810 shipped a removed gap.
  const GAPS: Array<[file: string, gap: string]> = [
    ["components/AndroidDevicePanel.tsx", "USB.{\"\\u00a0 \"}The screen"],
    ["components/BotProfileAvatarCard.tsx", "aria-label={\"Bot avatar.\\u00a0 Drop"],
    ["components/CompanionSection.tsx", "read.{\"\\u00a0 \"}Check MagicDNS"],
    ["components/ComputerPanel.tsx", "Connections.{\"\\u00a0 \"}Auto only"],
    ["components/ComputerPanel.tsx", "default.{\"\\u00a0 \"}When enabled"],
    ["components/ComputerPanel.tsx", "Off.{\"\\u00a0 \"}Choose ASCII"],
    ["components/EngineSetup.tsx", "platform.{\"\\u00a0 \"}Use the setup"],
    ["components/GroupSettingsPanel.tsx", "history.{\"\\u00a0 \"}Bot definitions"],
    ["components/GroupView.tsx", "attached.{\"\\u00a0 \"}Add more"],
    ["components/RoutinesPage.tsx", "answer.{\"\\u00a0 \"}Open its"],
    ["components/RoutinesPage.tsx", "work.{\"\\u00a0 \"}Every run"],
    ["components/SettingsModal.tsx", "subtitle={\"Anonymous product events — app opened, which features get used.\\u00a0 Never"],
    ["components/SettingsModal.tsx", "output.\\u00a0 Your email is only attached if you shared it during setup.\"}"],
    ["components/SettingsModal.tsx", "tools.{\"\\u00a0 \"}Errors"],
    ["components/SettingsModal.tsx", "subtitle={\"Early features may change while we test them.\\u00a0 They stay"],
    ["components/SettingsModal.tsx", "subtitle={\"Versions, configuration on/off state and a redacted server log tail.\\u00a0 Review"],
    ["components/SettingsModal.tsx", "subtitle={\"Shown in the sidebar.\\u00a0 Saved as you go.\"}"],
    ["components/SettingsModal.tsx", "subtitle={\"Which binary each engine runs.\\u00a0 Saved as you go.\"}"],
    ["components/SettingsPanel.tsx", "placeholder={\"Nothing remembered yet.\\u00a0 The bot"],
    ["components/SharedVpsRuntimeCard.tsx", "subtitle={\"The shared Linux sandbox running on your VPS, with a separate desktop for each bot.\\u00a0 Bots share"],
    ["components/SkillRecorderPage.tsx", "once.{\"\\u00a0 \"}Let every"],
    ["components/SkillRecorderPage.tsx", "remain.{\"\\u00a0 \"}The narration"],
    ["components/TeamMapPage.tsx", "turn.{\"\\u00a0 \"}Only you"],
    ["components/TeamMapPage.tsx", "yet.{\"\\u00a0 \"}Ask a"],
    ["components/WebhooksPanel.tsx", "again.{\"\\u00a0 \"}Read it there"],
    ["components/WebhooksPanel.tsx", "now.{\"\\u00a0 \"}Keep BotFleet"],
    ["components/WebhooksPanel.tsx", "yet.{\"\\u00a0 \"}Use the"],
    // Search results render the same sentences from this table, not from the modal.
    ["lib/settings-search.ts", "used.\\u00a0 Never"],
    ["lib/settings-search.ts", "them.\\u00a0 They stay"],
    ["lib/settings-search.ts", "tail.\\u00a0 Review"],
    ["lib/settings-search.ts", "sidebar.\\u00a0 Saved"],
  ];

  for (const [file, gap] of GAPS) {
    it(`${file} keeps ${gap.replaceAll("\\u00a0", "NBSP")}`, () => {
      const source = FILES.find((entry) => entry.rel === file);
      expect(source, `${file} is missing`).toBeDefined();
      expect(source!.text).toContain(gap);
    });
  }
});

describe("JSX attribute strings are not JavaScript strings", () => {
  // A quoted JSX attribute (subtitle="...") is read by the JSX compiler, not
  // the JavaScript parser, so `\u00a0` inside it is not an escape: it reaches
  // the screen as the six characters backslash, u, 0, 0, a, 0.  That is how the
  // Shared VPS card's subtitle printed "bot.\u00a0 Bots share".  The sentence
  // gap, and any other escape, belongs in a JS expression: ={"...\u00a0 ..."}.
  const ESCAPE_IN_QUOTED_ATTRIBUTE = /\s([A-Za-z][\w:-]*)="([^"]*\\(?:u[0-9a-fA-F{]|x[0-9a-fA-F]{2})[^"]*)"/g;

  function escapedAttributes(text: string): string[] {
    return [...text.matchAll(ESCAPE_IN_QUOTED_ATTRIBUTE)].map((match) => `${match[1]}="${match[2]}"`);
  }

  it("flags the quoted form and accepts the expression form", () => {
    expect(escapedAttributes('<Card subtitle="One.\\u00a0 Two." />')).toEqual(['subtitle="One.\\u00a0 Two."']);
    expect(escapedAttributes('<Card subtitle="One.\\x41 Two." />')).toHaveLength(1);
    expect(escapedAttributes('<Card\n  title="A"\n  subtitle="One.\\u00a0\n  Two."\n/>')).toHaveLength(1);
    expect(escapedAttributes('<Card subtitle={"One.\\u00a0 Two."} />')).toEqual([]);
    expect(escapedAttributes("<Card subtitle={`One.\\u00a0 Two.`} />")).toEqual([]);
    expect(escapedAttributes('<Card title="Plain" className="a b" />')).toEqual([]);
    // Only an escape is a problem; a regex-looking value without \u or \x is not.
    expect(escapedAttributes('<input pattern="\\d+" />')).toEqual([]);
  });

  it("finds no escape inside a quoted JSX attribute anywhere in the renderer", () => {
    const offenders: string[] = [];
    for (const { rel, text } of FILES) {
      if (!rel.endsWith(".tsx") || rel.endsWith(".test.tsx")) continue;
      for (const attribute of escapedAttributes(text)) offenders.push(`${rel}: ${attribute}`);
    }
    expect(offenders).toEqual([]);
  });
});
