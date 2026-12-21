/**
 * Mac control for Jarvis: drives apps through the Accessibility API (axhelper) behind a safety gate.
 *
 * Ideas adopted from Freefall: accessibility-first background control (pointer stays put),
 * numbered elements rechecked before acting, a confirm gate for risky buttons, never touching
 * password fields, pausing while the user is on the keyboard, an instant stop, modes
 * (act / dry-run / observe-only), an action log and per-app notes.
 */
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync, appendFileSync } from 'fs'
import { homedir } from 'os'
import { join } from 'path'

const HERE = import.meta.dir
const SRC = join(HERE, 'axhelper.swift')
const BIN = join(HERE, 'axhelper')
const STATE_DIR = join(homedir(), '.claude', 'channels', 'visionclaude', 'mac-control')
const CONFIG = join(STATE_DIR, 'config.json')
const LOG = join(STATE_DIR, 'actions.log')
const NOTES = join(STATE_DIR, 'app-notes.md')

export type Mode = 'act' | 'dry-run' | 'observe-only'
type Config = { mode: Mode; blocked_apps: string[] }

const DEFAULT_CONFIG: Config = {
  // act: really press and type · dry-run: say what would happen · observe-only: look, never act
  mode: 'act',
  // Apps Jarvis may never look at or touch.
  blocked_apps: ['1Password', 'Bitwarden', 'Dashlane', 'Keychain Access', 'Passwords', 'System Settings', 'LastPass'],
}

// Buttons and menu items whose effect is hard to undo: they need the user's yes first.
const RISKY = /\b(send|delete|remove|trash|erase|empty|buy|pay|purchase|order|checkout|check out|subscribe|install|uninstall|submit|confirm|transfer|post|publish|share|invite|sign out|log out|format|discard|unsubscribe|accept|approve|tweet)\b/i

let stopUntil = 0

export function stopMac(seconds = 60): void {
  stopUntil = Date.now() + seconds * 1000
  logAction({ tool: 'stop', result: `stopped for ${seconds}s` })
}

function ensureState(): void {
  mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 })
  if (!existsSync(CONFIG)) writeFileSync(CONFIG, JSON.stringify(DEFAULT_CONFIG, null, 2) + '\n', { mode: 0o600 })
}

export function loadConfig(): Config {
  ensureState()
  try {
    const c = JSON.parse(readFileSync(CONFIG, 'utf8')) as Partial<Config>
    const mode: Mode = c.mode === 'dry-run' || c.mode === 'observe-only' ? c.mode : 'act'
    return { mode, blocked_apps: Array.isArray(c.blocked_apps) ? c.blocked_apps : DEFAULT_CONFIG.blocked_apps }
  } catch {
    return DEFAULT_CONFIG
  }
}

function logAction(entry: Record<string, unknown>): void {
  ensureState()
  appendFileSync(LOG, JSON.stringify({ ts: new Date().toISOString(), ...entry }) + '\n', { mode: 0o600 })
}

async function ensureHelper(): Promise<void> {
  if (existsSync(BIN) && statSync(BIN).mtimeMs >= statSync(SRC).mtimeMs) return
  const p = Bun.spawn(['/usr/bin/swiftc', '-O', SRC, '-o', BIN], { stdout: 'ignore', stderr: 'pipe' })
  if ((await p.exited) !== 0) throw new Error(`building axhelper failed: ${await new Response(p.stderr).text()}`)
}

type HelperResult = { ok: boolean; code?: string; error?: string; [k: string]: unknown }

async function helper(args: string[]): Promise<HelperResult> {
  await ensureHelper()
  const p = Bun.spawn([BIN, ...args], { stdout: 'pipe', stderr: 'ignore' })
  const timer = setTimeout(() => p.kill(), 15_000)
  const text = await new Response(p.stdout).text()
  await p.exited
  clearTimeout(timer)
  try {
    return JSON.parse(text) as HelperResult
  } catch {
    return { ok: false, code: 'helper', error: 'The Mac helper gave no answer.' }
  }
}

function isBlocked(app: string, cfg: Config): boolean {
  const a = app.toLowerCase().trim()
  return cfg.blocked_apps.some(b => a === b.toLowerCase() || a.startsWith(b.toLowerCase()))
}

function appNotes(app: string): string | undefined {
  if (!existsSync(NOTES)) return undefined
  // Sections look like "## AppName" followed by bullet notes.
  const sections = readFileSync(NOTES, 'utf8').split(/^## /m)
  const hit = sections.find(s => s.split('\n')[0].trim().toLowerCase() === app.toLowerCase())
  return hit ? hit.split('\n').slice(1).join('\n').trim() : undefined
}

function textLooksSensitive(t: string): string | undefined {
  const digits = t.replace(/[\s-]/g, '')
  if (/\d{13,19}/.test(digits)) return 'That looks like a card number. I never type those.'
  if (/^\d{4,8}$/.test(t.trim())) return 'That looks like a one-time code or PIN. I never type those.'
  return undefined
}

function result(obj: unknown, isError = false) {
  return { content: [{ type: 'text' as const, text: typeof obj === 'string' ? obj : JSON.stringify(obj) }], isError }
}

// ── MCP tool definitions ────────────────────────────────────────────────────

export const macTools = [
  {
    name: 'mac_apps',
    description: 'List the apps running on the Mac and which one is in front. Use before mac_observe if unsure of the app name.',
    inputSchema: { type: 'object', properties: {} },
  },
  {
    name: 'mac_observe',
    description:
      "See an app's front window through Accessibility, without moving the pointer or bringing it forward: numbered buttons, links and fields (with their current text), plus visible text. " +
      'Also returns saved notes about that app. Observe again after any action that changes the window. Password fields are marked secure and never read.',
    inputSchema: {
      type: 'object',
      properties: { app: { type: 'string', description: 'App name, e.g. "Mail", "Google Chrome", "Spotify"' } },
      required: ['app'],
    },
  },
  {
    name: 'mac_act',
    description:
      'Press, focus or type into element #id from the last mac_observe of that app. The element is rechecked first; if the window changed you must observe again. ' +
      'Risky targets (Send, Delete, Buy, Install, Submit, Share…) are refused unless confirmed=true, which you may set only after the user said yes to that exact action. ' +
      '"type" replaces the field\'s text. Never use it for passwords, codes or card numbers.',
    inputSchema: {
      type: 'object',
      properties: {
        app: { type: 'string' },
        id: { type: 'number' },
        action: { type: 'string', enum: ['press', 'focus', 'type'] },
        text: { type: 'string', description: 'Text for "type"' },
        confirmed: { type: 'boolean', description: 'Only after the user explicitly approved this exact action' },
      },
      required: ['app', 'id', 'action'],
    },
  },
  {
    name: 'mac_key',
    description:
      'Send a keyboard shortcut to one app only (it need not be in front), e.g. "cmd+t", "ctrl+tab", "cmd+f", "down", "return". ' +
      'Return outside a search or address bar, cmd+delete and cmd+q need confirmed=true after the user said yes.',
    inputSchema: {
      type: 'object',
      properties: {
        app: { type: 'string' },
        combo: { type: 'string' },
        confirmed: { type: 'boolean' },
      },
      required: ['app', 'combo'],
    },
  },
  {
    name: 'mac_menu',
    description: 'Choose a menu bar item in an app, e.g. "File > New Window" or "View > Show Sidebar". Risky items need confirmed=true after the user said yes.',
    inputSchema: {
      type: 'object',
      properties: {
        app: { type: 'string' },
        path: { type: 'string', description: 'Menu path separated by ">"' },
        confirmed: { type: 'boolean' },
      },
      required: ['app', 'path'],
    },
  },
  {
    name: 'mac_note',
    description:
      'Save a short note about how an app works, for next time (e.g. "Search is the magnifier button at the top"). Notes come back with mac_observe. Never store personal data or secrets.',
    inputSchema: {
      type: 'object',
      properties: { app: { type: 'string' }, note: { type: 'string' } },
      required: ['app', 'note'],
    },
  },
]

export const macToolNames = new Set(macTools.map(t => t.name))

// ── Tool handler (the safety gate) ──────────────────────────────────────────

export async function handleMacTool(name: string, args: Record<string, unknown>) {
  const cfg = loadConfig()
  const app = String(args.app ?? '').trim()
  const confirmed = args.confirmed === true

  if (name === 'mac_apps') {
    const r = await helper(['apps'])
    if (r.ok && Array.isArray(r.apps)) r.apps = (r.apps as string[]).filter(a => !isBlocked(a, cfg))
    return result(r, !r.ok)
  }

  if (name === 'mac_note') {
    const note = String(args.note ?? '').replace(/\s+/g, ' ').trim().slice(0, 300)
    if (!app || !note) return result('app and note are required', true)
    ensureState()
    const existing = existsSync(NOTES) ? readFileSync(NOTES, 'utf8') : '# App notes (written by Jarvis)\n'
    const header = `## ${app}`
    const updated = existing.includes(`\n${header}\n`)
      ? existing.replace(`\n${header}\n`, `\n${header}\n- ${note}\n`)
      : `${existing.trimEnd()}\n\n${header}\n- ${note}\n`
    writeFileSync(NOTES, updated, { mode: 0o600 })
    return result({ ok: true, saved: note })
  }

  if (!app) return result('app is required', true)
  if (isBlocked(app, cfg)) {
    return result({ ok: false, code: 'blocked_app', error: `${app} is off-limits for Jarvis (blocked_apps in ${CONFIG}).` }, true)
  }

  if (name === 'mac_observe') {
    const r = await helper(['observe', app])
    const notes = r.ok ? appNotes(String(r.app ?? app)) : undefined
    if (notes) r.notes = notes
    r.mode = cfg.mode
    logAction({ tool: name, app, ok: r.ok, elements: Array.isArray(r.elements) ? r.elements.length : undefined })
    return result(r, !r.ok)
  }

  // Everything below changes something on the Mac.
  if (Date.now() < stopUntil) {
    return result({ ok: false, code: 'stopped', error: 'The user said stop. Do not continue this task unless they ask again.' }, true)
  }
  if (cfg.mode === 'observe-only') {
    return result({ ok: false, code: 'observe_only', error: 'Mac control is in observe-only mode. Tell the user what to click instead.' }, true)
  }

  if (name === 'mac_act') {
    const id = Number(args.id)
    const action = String(args.action ?? '')
    const text = String(args.text ?? '')
    if (!Number.isInteger(id) || !['press', 'focus', 'type'].includes(action)) return result('id and a valid action are required', true)
    if (action === 'type') {
      const why = textLooksSensitive(text)
      if (why) return result({ ok: false, code: 'sensitive_text', error: why }, true)
    }
    const d = await helper(['describe', app, String(id)])
    if (!d.ok) return result(d, true)
    const label = String(d.label ?? '')
    if (d.secure) return result({ ok: false, code: 'secure_field', error: 'That is a password field. Jarvis never types into those.' }, true)
    if (action === 'press' && RISKY.test(label) && !confirmed) {
      return result({ ok: false, code: 'needs_confirmation', error: `Pressing "${label}" in ${app} needs the user's yes. Ask them in one short sentence first.` }, true)
    }
    if (cfg.mode === 'dry-run') {
      logAction({ tool: name, app, id, action, label, dry_run: true })
      return result({ ok: true, dry_run: true, would: `${action} "${label}" in ${app}` })
    }
    const r = await helper(action === 'type' ? ['act', app, String(id), 'type', text] : ['act', app, String(id), action])
    logAction({ tool: name, app, id, action, label, confirmed, ok: r.ok, code: r.code })
    return result(r, !r.ok)
  }

  if (name === 'mac_key') {
    const combo = String(args.combo ?? '').trim()
    if (!combo) return result('combo is required', true)
    if (cfg.mode === 'dry-run') {
      logAction({ tool: name, app, combo, dry_run: true })
      return result({ ok: true, dry_run: true, would: `press ${combo} in ${app}` })
    }
    const r = await helper(['key', app, combo, ...(confirmed ? ['--confirmed'] : [])])
    logAction({ tool: name, app, combo, confirmed, ok: r.ok, code: r.code })
    return result(r, !r.ok)
  }

  if (name === 'mac_menu') {
    const path = String(args.path ?? '').trim()
    if (!path) return result('path is required', true)
    const last = path.split('>').pop() ?? ''
    if (RISKY.test(last) && !confirmed) {
      return result({ ok: false, code: 'needs_confirmation', error: `"${path}" in ${app} needs the user's yes. Ask them first.` }, true)
    }
    if (cfg.mode === 'dry-run') {
      logAction({ tool: name, app, path, dry_run: true })
      return result({ ok: true, dry_run: true, would: `choose ${path} in ${app}` })
    }
    const r = await helper(['menu', app, path])
    logAction({ tool: name, app, path, confirmed, ok: r.ok, code: r.code })
    return result(r, !r.ok)
  }

  return result(`unknown: ${name}`, true)
}

/** Keyboard shortcuts for the instant tab commands (no Claude call). Goes through the same gate. */
export async function instantKey(combo: string): Promise<{ ok: boolean; say: string }> {
  const cfg = loadConfig()
  if (Date.now() < stopUntil || cfg.mode !== 'act') return { ok: false, say: 'Mac control is paused right now.' }
  const apps = await helper(['apps'])
  const front = String(apps.frontmost ?? '')
  if (!front || isBlocked(front, cfg)) return { ok: false, say: "I can't do that in the app that's in front." }
  const r = await helper(['key', front, combo])
  logAction({ tool: 'instant_key', app: front, combo, ok: r.ok, code: r.code })
  return r.ok ? { ok: true, say: 'Done.' } : { ok: false, say: String(r.error ?? "That didn't work.") }
}
