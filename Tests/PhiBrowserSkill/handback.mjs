// Copyright 2026 Phinomenon Inc.
// Run with node --test Tests/PhiBrowserSkill/handback.mjs
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { mock, test } from 'node:test'

const scripts = new URL('../../tools/phi-browser-skill/scripts/', import.meta.url)

if (process.env.PHI_HANDBACK_FIXTURE) {
  // Preloaded in the runner child. Simulate the browser returning control
  // after 120 seconds, with no real socket, page, or wall-clock delay.
  let now = 0
  Date.now = () => now
  globalThis.setTimeout = (fn, ms) => {
    now += ms
    queueMicrotask(fn)
  }
  let handedAt
  const client = {
    close() {},
    send: async () => ({ targetInfos: [] }),
    phi: {
      peerAgentPid: process.pid,
      onEvent() {},
      async send(method) {
        if (method === 'agentSpace.handoff') handedAt = now
        if (method === 'agentSpace.create') return { windowId: 1, spaceId: 'fixture' }
        if (method === 'agentSpace.getOwnership') return { owner: 'user' }
        if (method !== 'agentSpace.list') return {}
        if (handedAt === undefined || process.env.PHI_HANDBACK_FIXTURE === 'finish')
          return { tasks: [] }
        const ownership = now - handedAt >= 120000 ? 'agent' : 'user'
        return { tasks: [{ taskId: 'fixture', ownership }] }
      },
    },
  }
  mock.module(new URL('lib/cdp.mjs', scripts), {
    namedExports: { ...await import(new URL('lib/cdp.mjs', scripts)), connectBrowser: async () => client },
  })
} else {
  function run(body, mode = 'resume', status = 0) {
    const env = { ...process.env, PHI_HANDBACK_FIXTURE: mode, PHI_NO_SESSION_MIRROR: '1',
                  CODEX_THREAD_ID: 'fixture' }
    if (mode === 'other') {
      delete env.CODEX_THREAD_ID
      delete env.CODEX_SANDBOX
    }
    const child = spawnSync(process.execPath, [
      '--experimental-test-module-mocks', '--import', import.meta.url,
      fileURLToPath(new URL('runner.mjs', scripts)),
    ], { env, input: "await enterContext({kind:'agent', name:'fixture'})\n" + body,
         encoding: 'utf8', timeout: 10000 })
    assert.equal(child.status, status, child.stderr)
    if (status) assert.match(child.stderr, /user is controlling/)
    return JSON.parse(child.stdout)
  }

  test('plain handOff keeps Codex waiting for handback', () => {
    assert.deepEqual(run('await handOff()'), { handback: { owner: 'agent' } })
  })
  test('Codex explicit wait survives the old 100 second deadline', () => {
    assert.deepEqual(run("cliLog(await handOffAndWait('test'))"), { owner: 'agent' })
  })
  test('explicit timeout does not start a second wait', () => {
    assert.deepEqual(run("cliLog(await handOffAndWait('test', {timeout: 1}))"), { timedOut: true })
  })
  test('blocked action waits for handback and retains the action failure', () => {
    const script = "await handOffAndWait('test', {timeout: 0})\nawait openTab('about:blank')"
    assert.deepEqual(run(script, 'resume', 1), { handback: { owner: 'agent' } })
  })
  test('other hosts keep short waits and nonblocking handOff', () => {
    assert.deepEqual(run("cliLog(await handOffAndWait('test'))", 'other'), { timedOut: true })
    assert.deepEqual(run('cliLog(await handOff())', 'other'), { done: true })
  })
  test('Finish ends the wait without resuming', () => {
    assert.deepEqual(run('await handOff()', 'finish'), { handback: { gone: true, reason: 'finished' } })
  })
}
