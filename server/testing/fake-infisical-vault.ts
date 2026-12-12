// A fake Infisical vault for tests that need a webhook's signing secret to
// exist.  A webhook's secret lives in Infisical and nowhere else, so a suite
// that creates one has to have somewhere to put it: this is an https site
// (the client refuses anything else) with a read-only token and a write
// token, an upsert that answers 404 for a name it does not hold yet, and a
// list that returns values.  The test process keeps what the vault holds, so
// a caller reads the secret from here the way an operator reads it from
// Infisical.  Where no openssl runs there is no certificate, the vault does
// not start, and the suites that need one skip.
import { spawnSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { createServer as createHttpsServer, type Server as HttpsServer } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { z } from "zod";

import { removeTempDir } from "./cleanup.ts";
import { makeTestTls } from "./test-tls.ts";

const PROJECT_ID = "11111111-1111-4111-8111-111111111111";
const ENVIRONMENT = "prod";
const SECRET_PATH = "/botfleet";
const READ_TOKEN = "st.fixture-vault-read";
const WRITE_TOKEN = "st.fixture-vault-write";

/** The body the client sends.  A `PATCH` updates a name the vault already
 *  holds, and the `POST` that creates a missing one adds `type: "shared"`.
 *  Strict on purpose: a change to the client's body has to fail here instead
 *  of passing through a fake that quietly accepts anything. */
export const writeSchema = z.object({
  workspaceId: z.string(),
  environment: z.string(),
  secretPath: z.string(),
  secretValue: z.string().min(1),
  type: z.literal("shared").optional(),
}).strict();

export type WritePayload = z.infer<typeof writeSchema>;

/** Every body the fake vault answers with. */
type VaultReply =
  | { message: string }
  | {
    workspace: string;
    projectId: string;
    scopes: Array<{ environment: string; secretPath: string }>;
    permissions: string[];
    expiresAt: null;
  }
  | { secrets: Array<{ secretKey: string; secretValue?: string }> }
  | { secret: { secretKey: string } };

/** The Infisical section a server is saved with, pointed at this vault. */
export interface FakeVaultSettings {
  enabled: boolean;
  authMethod: "service-token";
  siteUrl: string;
  projectId: string;
  environment: string;
  secretPath: string;
  token: string;
  writeToken: string;
  writeThrough: boolean;
  readSources: string[];
}

export interface FakeInfisicalVault {
  /** The https site a server is pointed at. */
  readonly siteUrl: string;
  /** The certificate a child process has to trust through NODE_EXTRA_CA_CERTS. */
  readonly certPath: string;
  /** Settings that point a server at this vault. */
  settings(): FakeVaultSettings;
  /** Settings that take the vault back out again. */
  clearedSettings(): FakeVaultSettings;
  /** The value the vault holds under `name`, or "" when it holds none. */
  secretFor(name: string): string;
  close(): Promise<void>;
}

/** Whether this machine can make the throwaway certificate the vault needs. */
export function fakeVaultAvailable(): boolean {
  const probe = spawnSync("openssl", ["version"], { stdio: "pipe", timeout: 10_000 });
  return !probe.error && probe.status === 0;
}

function handler(
  req: IncomingMessage,
  res: ServerResponse,
  port: () => number,
  values: Map<string, string>,
): void {
  const url = new URL(req.url ?? "/", `https://127.0.0.1:${port()}`);
  const bearer = /^Bearer\s+(.+)$/i.exec(req.headers.authorization ?? "")?.[1].trim() ?? "";
  const permissions = bearer === WRITE_TOKEN ? ["write"] : bearer === READ_TOKEN ? ["read"] : null;
  const reply = (status: number, body: VaultReply): void => {
    res.writeHead(status, { "content-type": "application/json" });
    res.end(JSON.stringify(body));
  };
  if (req.method === "GET" && url.pathname === "/api/v2/service-token") {
    if (!permissions) { reply(401, { message: "unauthorized" }); return; }
    reply(200, {
      workspace: PROJECT_ID,
      projectId: PROJECT_ID,
      scopes: [{ environment: ENVIRONMENT, secretPath: SECRET_PATH }],
      permissions,
      expiresAt: null,
    });
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/v3/secrets/raw") {
    if (bearer !== READ_TOKEN) { reply(401, { message: "unauthorized" }); return; }
    if (url.searchParams.get("workspaceId") !== PROJECT_ID || url.searchParams.get("environment") !== ENVIRONMENT) {
      reply(400, { message: "wrong scope" });
      return;
    }
    const viewValues = url.searchParams.get("viewSecretValue") === "true";
    reply(200, {
      secrets: [...values].map(([secretKey, secretValue]) => (viewValues ? { secretKey, secretValue } : { secretKey })),
    });
    return;
  }
  const rawPrefix = "/api/v3/secrets/raw/";
  if ((req.method === "PATCH" || req.method === "POST") && url.pathname.startsWith(rawPrefix)) {
    if (bearer !== WRITE_TOKEN) { reply(401, { message: "unauthorized" }); return; }
    const name = decodeURIComponent(url.pathname.slice(rawPrefix.length));
    let raw = "";
    req.setEncoding("utf8");
    req.on("data", (chunk: string) => { raw += chunk; });
    req.on("end", () => {
      let body: unknown;
      try {
        body = JSON.parse(raw || "{}");
      } catch {
        res.writeHead(400, { "content-type": "application/json" });
        res.end(JSON.stringify({ message: "invalid payload" }));
        return;
      }
      const parsed = writeSchema.safeParse(body);
      if (!parsed.success || parsed.data.workspaceId !== PROJECT_ID || parsed.data.environment !== ENVIRONMENT ||
          parsed.data.secretPath !== SECRET_PATH) {
        res.writeHead(400, { "content-type": "application/json" });
        res.end(JSON.stringify({ message: "wrong scope or empty value" }));
        return;
      }
      // Infisical answers 404 for a name it does not hold yet; the client then creates it.
      if (req.method === "PATCH" && !values.has(name)) {
        res.writeHead(404, { "content-type": "application/json" });
        res.end(JSON.stringify({ message: "not found" }));
        return;
      }
      values.set(name, parsed.data.secretValue);
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ secret: { secretKey: name } }));
    });
    return;
  }
  reply(404, { message: "not found" });
}

/** Start the vault on a free loopback port, or answer null where no
 *  certificate can be made. */
export async function startFakeInfisicalVault(): Promise<FakeInfisicalVault | null> {
  const dir = mkdtempSync(join(tmpdir(), "omb-vault-"));
  const tls = makeTestTls(dir);
  if (!tls) {
    await removeTempDir(dir);
    return null;
  }
  const values = new Map<string, string>();
  let port = 0;
  const server: HttpsServer = createHttpsServer({ key: tls.key, cert: tls.cert }, (req, res) => handler(req, res, () => port, values));
  await new Promise<void>((resolve) => { server.listen(0, "127.0.0.1", resolve); });
  // SAFETY: a listening server always answers an address object, and only the
  // port is read from it.
  port = (server.address() as { port: number }).port;
  const siteUrl = `https://127.0.0.1:${port}`;
  return {
    siteUrl,
    certPath: tls.certPath,
    settings: () => ({
      enabled: true,
      authMethod: "service-token",
      siteUrl,
      projectId: PROJECT_ID,
      environment: ENVIRONMENT,
      secretPath: SECRET_PATH,
      token: READ_TOKEN,
      writeToken: WRITE_TOKEN,
      writeThrough: true,
      readSources: [],
    }),
    clearedSettings: () => ({
      enabled: false,
      authMethod: "service-token",
      siteUrl: "",
      projectId: "",
      environment: ENVIRONMENT,
      secretPath: SECRET_PATH,
      token: "",
      writeToken: "",
      writeThrough: false,
      readSources: [],
    }),
    secretFor: (name) => values.get(name) ?? "",
    close: async () => {
      await new Promise<void>((resolve) => { server.close(() => resolve()); });
      await removeTempDir(dir);
    },
  };
}

/** The environment a child process needs to trust this vault.  Empty when
 *  there is no vault, so a suite can spread it without a conditional. */
export function vaultEnv(vault: FakeInfisicalVault | null) {
  if (!vault) return {};
  return { NODE_EXTRA_CA_CERTS: vault.certPath };
}

/** Point a running server at the vault.  The tokens stay in that process:
 *  the save carries them the way an operator's external store would. */
export async function enableFakeVault(baseUrl: string, vault: FakeInfisicalVault): Promise<void> {
  const saved = await fetch(`${baseUrl}/api/config?secretStorage=external`, {
    method: "PUT",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ infisical: vault.settings() }),
  });
  if (!saved.ok) throw new Error(`the fake vault could not be turned on: HTTP ${saved.status}`);
}

/** Take the vault back out, so a later test sees an unconfigured server. */
export async function disableFakeVault(baseUrl: string, vault: FakeInfisicalVault): Promise<void> {
  await fetch(`${baseUrl}/api/config?secretStorage=external`, {
    method: "PUT",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ infisical: vault.clearedSettings() }),
  });
}
