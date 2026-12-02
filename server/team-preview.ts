import { isBotPackage, parseBotPackage } from "./bot-package.ts";
import type { JsonValue } from "./schema.ts";
import { parseTeamManifest } from "./team-manifest.ts";

interface TeamPreview {
  kind: "package" | "team";
  name: string;
  description: string;
  members: { name: string; title: string }[];
  chiefOfStaff?: string;
  rooms: number;
  playbooks: number;
  routines: number;
  apps: { label: string; optional: boolean }[];
}

/** Parse the same document as the importer, without touching the store. */
export function previewTeamDocument(document: JsonValue): TeamPreview {
  if (isBotPackage(document)) {
    const pkg = parseBotPackage(document).package;
    return {
      kind: "package",
      name: pkg.name,
      description: pkg.summary,
      members: pkg.agents.map((agent) => ({ name: agent.name, title: agent.title ?? "" })),
      chiefOfStaff: pkg.agents.find((agent) => agent.key === pkg.chiefOfStaff)?.name,
      rooms: pkg.rooms?.length ?? 0,
      playbooks: pkg.playbooks?.length ?? 0,
      routines: pkg.routines?.length ?? 0,
      apps: pkg.requirements.apps.map((app) => ({ label: app.label, optional: app.optional === true })),
    };
  }
  const manifest = parseTeamManifest(document);
  return {
    kind: "team",
    name: manifest.team.name,
    description: manifest.team.description ?? "",
    members: manifest.team.members.map((member) => ({ name: member.name, title: member.title })),
    // The importer deliberately ignores v1's room and creates a room only
    // for a folder import with mode=project.
    rooms: 0,
    playbooks: 0,
    routines: 0,
    apps: [],
  };
}
