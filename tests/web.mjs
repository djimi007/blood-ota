// Updates a real page in Chrome through every case. Needs node 22+, bash, openssl, Chrome and blood.
//   node tests/web.mjs            builds the wasm files first
//   node tests/web.mjs --built    uses build/web/{1,2,3}.wasm
import { execFileSync, spawn } from 'node:child_process'
import { appendFileSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

process.chdir(join(import.meta.dirname, '..'))
const work = 'build/web', site = `${work}/site`, PORT = 8124
const newKey = () => execFileSync('bash', ['-c', 'openssl ecparam -name prime256v1 -genkey -noout -outform DER | openssl base64 -A'], { encoding: 'utf8' })
if (!process.argv.includes('--built')) {
  mkdirSync(work, { recursive: true })
  // Blood loads the whole workspace, and the desktop demo needs its settings to load.
  execFileSync('bash', ['ota.sh', 'config', 'linux-x64', 'tests/demo/settings.blood', 'demo'], { stdio: 'ignore',
    env: { ...process.env, OTA_ENV_FILE: 'none', OTA_PRIVATE_KEY: newKey(), OTA_APP: 'ota-demo', OTA_VERSION: '1', OTA_URL: '' } })
  const source = 'tests/web_demo/main.blood', keep = readFileSync(source, 'utf8')
  try {
    for (const n of [1, 2, 3]) {
      writeFileSync(source, keep.replace('i32 = 1', `i32 = ${n}`))
      execFileSync('blood', ['build', 'web_demo.number', '--target', 'wasm32-unknown-unknown', '--emit', 'cdylib', '-o', `${work}/${n}.wasm`], { stdio: 'inherit' })
    }
  } finally { writeFileSync(source, keep) }
}
rmSync(site, { recursive: true, force: true })
mkdirSync(site, { recursive: true })
copyFileSync('web/ota.js', `${site}/ota.js`)
writeFileSync(`${site}/index.html`, `<!doctype html><script type="module">
import * as ota from './ota.js'
import config from './ota-config.js'
window.run = async (...calls) => {
  const { instance } = await WebAssembly.instantiate(await ota.load(config, './app.wasm'), {})
  const seen = [instance.exports.number()]
  for (const c of calls) seen.push(c === 'healthy' ? ota.healthy(config) ?? 'healthy' : await ota.check(config, c === 'check'))
  return seen.join(', ')
}</script>`)

const env = { ...process.env, OTA_ENV_FILE: 'none', OTA_PRIVATE_KEY: newKey(), OTA_APP: 'web-demo', OTA_VERSION: '1', OTA_URL: `http://127.0.0.1:${PORT}/up`, OTA_OUT: `${site}/up` }
const ota = (args, more = {}) => execFileSync('bash', ['ota.sh', ...args], { env: { ...env, ...more }, stdio: ['ignore', 'ignore', 'ignore'] })
const sleep = ms => new Promise(r => setTimeout(r, ms))
const install = n => { ota(['config', 'web', `${site}/ota-config.js`]); copyFileSync(`${work}/${n}.wasm`, `${site}/app.wasm`) }
const publish = async (n, more) => { rmSync(`${site}/up`, { recursive: true, force: true }); await sleep(1100); ota(['sign', 'web', `${work}/${n}.wasm`], more) }
const file = () => `${site}/up/${readdirSync(`${site}/up`).find(f => f.endsWith('.wasm'))}`

const types = { html: 'text/html', js: 'text/javascript', wasm: 'application/wasm', txt: 'text/plain' }
const server = createServer((q, a) => {
  const path = site + (q.url === '/' ? '/index.html' : q.url)
  if (!existsSync(path)) { a.writeHead(404).end(); return }
  a.writeHead(200, { 'content-type': types[path.split('.').pop()], 'cache-control': 'no-store' }).end(readFileSync(path))
}).listen(PORT, '127.0.0.1')

const chrome = [process.env.CHROME, 'C:/Program Files/Google/Chrome/Application/chrome.exe', '/usr/bin/google-chrome',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'].find(p => p && existsSync(p))
const profile = mkdtempSync(join(tmpdir(), 'ota-chrome-'))
const browser = spawn(chrome, ['--headless=new', '--no-first-run', '--no-sandbox', '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'], { stdio: 'ignore' })
let count = 0
try {
  const portFile = join(profile, 'DevToolsActivePort')
  for (let i = 0; !existsSync(portFile) && i < 100; i++) await sleep(200)
  await sleep(300)
  const port = readFileSync(portFile, 'utf8').split('\n')[0]
  const page = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find(t => t.type === 'page')
  const socket = new WebSocket(page.webSocketDebuggerUrl)
  await new Promise(r => { socket.onopen = r })
  let id = 0
  const send = (method, params = {}) => new Promise(resolve => {
    const mine = ++id
    const hear = e => { const m = JSON.parse(e.data); if (m.id === mine) { socket.removeEventListener('message', hear); resolve(m.result) } }
    socket.addEventListener('message', hear)
    socket.send(JSON.stringify({ id: mine, method, params }))
  })
  const open = async (...calls) => {
    await send('Page.navigate', { url: `http://127.0.0.1:${PORT}/` })
    const r = await send('Runtime.evaluate', { awaitPromise: true, returnByValue: true, expression:
      `(async () => { while (!window.run) await new Promise(r => setTimeout(r, 20)); return run(...${JSON.stringify(calls)}) })()` })
    return r.exceptionDetails ? `threw ${r.exceptionDetails.exception?.description}` : r.result.value
  }
  const expect = async (what, want, ...calls) => {
    const got = await open(...calls)
    if (got !== want) throw new Error(`FAILED ${what}\n  want ${want}\n  got  ${got}`)
    count++
    console.log(`ok  ${what}`)
  }

  install(1)
  await expect('runs without any update', '1')
  await expect('a missing file is not fatal', `1, failed: ${env.OTA_URL}/web.txt: 404`, 'check')
  await publish(2); appendFileSync(file(), 'x')
  await expect('refuses a changed program', '1, failed: wrong hash', 'check')
  await publish(2)
  const text = readFileSync(`${site}/up/web.txt`, 'utf8').split('\n'); text[4] = '1999999999'
  writeFileSync(`${site}/up/web.txt`, text.join('\n'))
  await expect('refuses a changed description', '1, failed: wrong signature', 'check')
  await publish(2, { OTA_PRIVATE_KEY: newKey() })
  await expect('refuses another key', '1, failed: wrong signature', 'check')
  await publish(2, { OTA_APP: 'other' })
  await expect('ignores another app', '1, up to date', 'check')
  await publish(2, { OTA_VERSION: '2' })
  await expect('ignores another app version', '1, up to date', 'check')
  // DER signatures vary in length, so try enough of them to meet every shape.
  for (let i = 0; i < 12; i++) {
    ota(['sign', 'web', `${work}/2.wasm`], { OTA_VERSION: '2' })
    if (await open('check') !== '1, up to date') throw new Error('FAILED a valid signature was refused')
  }
  count++; console.log('ok  reads signatures of every shape')

  await publish(2)
  await expect('takes a good update', '1, ready', 'check')
  await expect('runs it after a reload', '2, healthy, up to date', 'healthy', 'check')
  await expect('waits an hour between checks', '2, healthy, too soon', 'healthy', 'hourly')
  for (let i = 0; i < 4; i++) await expect(`a healthy update stays (${i + 1})`, '2, healthy', 'healthy')
  const older = readFileSync(`${site}/up/web.txt`)
  await publish(3)
  await expect('updates an update', '2, healthy, ready', 'healthy', 'check')
  await expect('runs the newest', '3, healthy', 'healthy')
  writeFileSync(`${site}/up/web.txt`, older)
  await expect('refuses a downgrade', '3, healthy, up to date', 'healthy', 'check')

  await publish(2)
  await expect('takes an update that never gets healthy', '3, healthy, ready', 'healthy', 'check')
  await expect('first start', '2')
  await expect('second start', '2')
  await expect('goes back to the file on the server', '1')
  await expect('does not take it again', '1, up to date', 'check')
  await publish(3)
  await expect('takes the next good update', '1, ready', 'check')
  await expect('and runs it', '3, healthy', 'healthy')
  rmSync(`${site}/up`, { recursive: true })
  await expect('works when the update server is gone', '3, healthy', 'healthy')
  await sleep(1100); install(1)
  await expect('a newer deployed page wins', '1')
  writeFileSync(`${work}/not.wasm`, 'not wasm')
  copyFileSync(`${work}/not.wasm`, `${work}/bad.wasm`)
  await publish('bad')
  await expect('takes a file that is not wasm', '1, ready', 'check')
  await open(); await open()
  await expect('and leaves it after two failed starts', '1')
  console.log(`${count} checks passed in Chrome`)
} finally {
  const gone = new Promise(r => browser.once('exit', r))
  browser.kill(); server.close(); server.closeAllConnections()
  await gone; await sleep(500)
  try { rmSync(profile, { recursive: true, force: true, maxRetries: 5 }) } catch { /* Chrome may still hold a file */ }
}
process.exit(0)
