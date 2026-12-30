// Signed over-the-air updates for a Blood program built as WebAssembly. An update is a newer signed .wasm
// file, kept in the browser and used from the next page load. Needs HTTPS (or localhost).
//
//   import config from './ota-config.js'          // written by `ota.sh config web`
//   import { load, healthy, check } from './ota.js'
//   const bytes = await load(config, './app.wasm')
//   const { instance } = await WebAssembly.instantiate(bytes, imports)
//   ... start the app ...
//   healthy(config)
//   check(config)

const FORMAT = 'blood-ota-1', TARGET = 'web'
const MAX_STARTS = 2, MAX_BYTES = 64 << 20, CHECK_EVERY_MS = 60 * 60 * 1000

/** The newest good build: a stored update, or else the file at `bundled`. Returns its bytes. */
export async function load(config, bundled) {
  const update = await loadUpdate(config).catch(() => null)
  if (update) return update
  running.set(config.app, config.build)
  const reply = await fetch(bundled)
  if (!reply.ok) throw new Error(`${bundled}: ${reply.status}`)
  return reply.arrayBuffer()
}

/** Call once the program works. An update that starts twice without this is dropped. */
export function healthy(config) {
  const state = read(config)
  if (state.starts && state.build === running.get(config.app)) write(config, { ...state, starts: 0 })
}

/**
 * Looks for an update and stores it for the next page load. At most once an hour, unless `now` is true.
 * Never throws. Returns 'off', 'too soon', 'up to date', 'ready' or 'failed: <why>'.
 */
export async function check(config, now = false) {
  if (!config.url) return 'off'
  try {
    const last = read(config).checked ?? 0
    if (!now && Date.now() >= last && Date.now() - last < CHECK_EVERY_MS) return 'too soon'
    write(config, { ...read(config), checked: Date.now() })
    const text = new TextDecoder().decode(await get(`${config.url}/${TARGET}.txt`, 4096))
    const m = await manifest(config, text)
    const state = read(config)
    const newest = Math.max(running.get(config.app) ?? config.build, state.build ?? 0)
    if (!m.fits || m.build <= newest || m.build === state.bad) return 'up to date'

    const bytes = await get(`${config.url}/${TARGET}-${m.build}.wasm`, MAX_BYTES)
    if (await sha256(bytes) !== m.hash) throw new Error('wrong hash')
    const store = await caches.open(place(config))
    await store.put(`/${m.build}.wasm`, new Response(bytes))
    // Last: from here on the next page load uses it.
    write(config, { ...read(config), build: m.build, text, starts: 0 })
    await forget(config, m.build)
    return 'ready'
  } catch (e) {
    return `failed: ${e.message}`
  }
}

/** The build each app on this page runs. */
const running = new Map()

async function loadUpdate(config) {
  const state = read(config)
  // A newer deployed page contains newer code than the stored update.
  if (!state.build || state.build <= config.build) return null
  try {
    if (state.starts >= MAX_STARTS) throw new Error('did not start')
    const m = await manifest(config, state.text)
    if (!m.fits || m.build !== state.build) throw new Error('not for this app')
    const store = await caches.open(place(config))
    const bytes = await (await store.match(`/${m.build}.wasm`)).arrayBuffer()
    if (await sha256(bytes) !== m.hash) throw new Error('wrong hash')
    write(config, { ...state, starts: (state.starts ?? 0) + 1 })
    running.set(config.app, m.build)
    return bytes
  } catch {
    write(config, { bad: state.build, checked: state.checked })
    await forget(config, 0)
    return null
  }
}

/** Reads the signed text: format, target, app, version, build, SHA-256, signature of the first six lines. */
async function manifest(config, text) {
  const lines = text.split('\n')
  if (lines.length < 7) throw new Error('incomplete')
  const key = await crypto.subtle.importKey(
    'spki', bytesOf(config.key), { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify'])
  const signed = new TextEncoder().encode(lines.slice(0, 6).join('\n') + '\n')
  const good = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, rawSignature(bytesOf(lines[6])), signed)
  if (!good) throw new Error('wrong signature')
  const [format, target, app, version, build, hash] = lines
  if (format !== FORMAT) throw new Error('unknown format')
  const fits = target === TARGET && app === config.app && Number(version) === config.version
  return { fits, build: Number(build), hash }
}

/** Web Crypto wants r and s as 32 bytes each, not the DER that openssl writes. */
function rawSignature(der) {
  const raw = new Uint8Array(64)
  let at = 2
  for (const end of [32, 64]) {
    if (der[at] !== 2) throw new Error('bad signature')
    let part = der.subarray(at + 2, at + 2 + der[at + 1])
    at += 2 + der[at + 1]
    while (part.length > 32 && part[0] === 0) part = part.subarray(1)
    if (part.length > 32) throw new Error('bad signature')
    raw.set(part, end - part.length)
  }
  return raw
}

async function get(url, limit) {
  const reply = await fetch(url, { cache: 'no-store' })
  if (!reply.ok) throw new Error(`${url}: ${reply.status}`)
  const bytes = await reply.arrayBuffer()
  if (bytes.byteLength > limit) throw new Error(`${url} is too big`)
  return bytes
}

async function sha256(bytes) {
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))
  return Array.from(hash, b => b.toString(16).padStart(2, '0')).join('')
}

const bytesOf = text => Uint8Array.from(atob(text.trim()), c => c.charCodeAt(0))
const place = config => `blood-ota:${config.app}`
const read = config => JSON.parse(localStorage.getItem(place(config)) ?? '{}')
const write = (config, state) => localStorage.setItem(place(config), JSON.stringify(state))

async function forget(config, keep) {
  const store = await caches.open(place(config))
  for (const request of await store.keys()) {
    if (!request.url.endsWith(`/${keep}.wasm`)) await store.delete(request)
  }
}
