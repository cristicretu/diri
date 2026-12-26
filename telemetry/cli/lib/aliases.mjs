// Local-only friend aliases: maps Support IDs (`D-XXXXXXXX`) to human names
// on the investigator's machine without ever uploading OS usernames.
// Stored at $DIRI_DEBUG_ALIASES or ~/.config/diri-debug/aliases.json.

import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

const SUPPORT_ID_RE = /^D-?([0-9A-Z]{8})$/i;
const MAX_ALIAS_CHARS = 64;

/** @param {Record<string, string | undefined>} env */
export function defaultAliasesPath(env) {
  if (env.DIRI_DEBUG_ALIASES) return env.DIRI_DEBUG_ALIASES;
  const home = env.HOME ?? homedir();
  return join(home, ".config", "diri-debug", "aliases.json");
}

/**
 * Normalizes `D-7K3MQ9XA` / `d-7k3mq9xa` / `d7k3mq9xa` → `D-7K3MQ9XA`.
 * Returns `null` if not a full 8-character Support ID.
 * @param {unknown} raw
 * @returns {string | null}
 */
export function normalizeSupportId(raw) {
  if (typeof raw !== "string") return null;
  const match = raw.trim().match(SUPPORT_ID_RE);
  return match ? `D-${match[1].toUpperCase()}` : null;
}

/**
 * Strips control characters, trims whitespace, and bounds to 64 characters.
 * @param {unknown} raw
 * @returns {string}
 */
export function sanitizeAlias(raw) {
  if (typeof raw !== "string") return "";
  return [...raw.replace(/[\u0000-\u001f\u007f-\u009f]/g, "")]
    .slice(0, MAX_ALIAS_CHARS)
    .join("")
    .trim();
}

/**
 * Reads local aliases (`{ "D-XXXXXXXX": "name" }`). Missing file returns `{}`.
 * @param {Record<string, string | undefined>} env
 * @returns {Record<string, string>}
 */
export function loadAliases(env) {
  const path = defaultAliasesPath(env);
  if (!existsSync(path)) return {};
  let parsed;
  try {
    parsed = JSON.parse(readFileSync(path, "utf8"));
  } catch (err) {
    throw new Error(`${path}: ${err.message}`);
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new Error(`${path}: expected a JSON object mapping Support IDs to names`);
  }
  /** @type {Record<string, string>} */
  const out = {};
  for (const [key, value] of Object.entries(parsed)) {
    const sid = normalizeSupportId(key);
    const alias = sanitizeAlias(value);
    if (sid && alias) out[sid] = alias;
  }
  return out;
}

/**
 * Writes aliases atomically with private file permissions (0600).
 * @param {Record<string, string | undefined>} env
 * @param {Record<string, string>} aliases
 * @returns {string} path written
 */
export function saveAliases(env, aliases) {
  const path = defaultAliasesPath(env);
  const dir = dirname(path);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  /** @type {Record<string, string>} */
  const sorted = {};
  for (const sid of Object.keys(aliases).sort()) {
    const norm = normalizeSupportId(sid);
    const alias = sanitizeAlias(aliases[sid]);
    if (norm && alias) sorted[norm] = alias;
  }
  const tmp = join(dir, `.aliases.${process.pid}.${Date.now()}.tmp`);
  writeFileSync(tmp, `${JSON.stringify(sorted, null, 2)}\n`, { mode: 0o600 });
  renameSync(tmp, path);
  return path;
}

/**
 * Looks up the local alias for a Support ID.
 * @param {Record<string, string>} aliases
 * @param {string | null | undefined} supportId
 * @returns {string | null}
 */
export function aliasFor(aliases, supportId) {
  if (!aliases) return null;
  const sid = normalizeSupportId(supportId);
  return (sid && aliases[sid]) || null;
}

/**
 * Display name for an install/row: prefers the local alias when set, otherwise
 * falls back to the server-side `name`, or `null` when neither is present.
 * @param {{ support_id?: string | null, name?: string | null } | null | undefined} row
 * @param {Record<string, string>} aliases
 * @returns {string | null}
 */
export function displayName(row, aliases) {
  const local = aliasFor(aliases, row?.support_id);
  if (local) return local;
  const server = typeof row?.name === "string" && row.name.trim() ? row.name : null;
  return server;
}

/**
 * Returns local alias entries whose alias contains `query` (case-insensitive),
 * exact matches first.
 * @param {Record<string, string>} aliases
 * @param {string} query
 * @returns {Array<{ support_id: string, alias: string, exact: boolean }>}
 */
export function findAliasMatches(aliases, query) {
  const q = (query ?? "").trim().toLowerCase();
  if (!q || !aliases) return [];
  const hits = [];
  for (const [support_id, alias] of Object.entries(aliases)) {
    const low = alias.toLowerCase();
    if (low.includes(q)) hits.push({ support_id, alias, exact: low === q });
  }
  return hits.sort((a, b) => Number(b.exact) - Number(a.exact) || a.support_id.localeCompare(b.support_id));
}

/**
 * Sets a local alias for a Support ID and persists the file.
 * @param {Record<string, string | undefined>} env
 * @param {string} supportIdRaw
 * @param {string} aliasRaw
 */
export function setAlias(env, supportIdRaw, aliasRaw) {
  const support_id = normalizeSupportId(supportIdRaw);
  if (!support_id) throw new Error(`invalid Support ID "${supportIdRaw ?? ""}" (expected D-XXXXXXXX)`);
  const alias = sanitizeAlias(aliasRaw);
  if (!alias) throw new Error("alias name must be non-empty");
  const aliases = loadAliases(env);
  aliases[support_id] = alias;
  const path = saveAliases(env, aliases);
  return { support_id, alias, path };
}

/**
 * Removes a local alias by Support ID or exact alias name and persists the file.
 * @param {Record<string, string | undefined>} env
 * @param {string} targetRaw
 */
export function removeAlias(env, targetRaw) {
  const target = (targetRaw ?? "").trim();
  if (!target) throw new Error("alias rm needs a Support ID or alias name");
  const aliases = loadAliases(env);
  const sid = normalizeSupportId(target);
  if (sid) {
    if (!aliases[sid]) throw new Error(`no alias for ${sid}`);
    const alias = aliases[sid];
    delete aliases[sid];
    const path = saveAliases(env, aliases);
    return { support_id: sid, alias, path };
  }
  const matches = Object.entries(aliases).filter(([, alias]) => alias.toLowerCase() === target.toLowerCase());
  if (matches.length === 0) throw new Error(`no alias matches "${target}"`);
  if (matches.length > 1) {
    const list = matches.map(([id, name]) => `  ${id}  ${name}`).join("\n");
    throw new Error(`"${target}" matches ${matches.length} aliases; pass a Support ID:\n${list}`);
  }
  const [[matchedSid, alias]] = matches;
  delete aliases[matchedSid];
  const path = saveAliases(env, aliases);
  return { support_id: matchedSid, alias, path };
}
