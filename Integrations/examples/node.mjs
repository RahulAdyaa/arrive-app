#!/usr/bin/env node
// Simulate a four-batch export using only Node built-ins.
import { spawnSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { isAbsolute } from 'node:path'
import { setTimeout as wait } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'

const args = process.argv.slice(2)
if (args.some(arg => !['--fail', '--fast'].includes(arg))) {
  console.error('Usage: node.mjs [--fail] [--fast]')
  process.exit(64)
}
const cli = process.env.ARRIVE_CLI || fileURLToPath(new URL('../../dist/arrivectl', import.meta.url))
if (!isAbsolute(cli)) {
  console.error('Set ARRIVE_CLI to an absolute path.')
  process.exit(69)
}

const stop = new AbortController()
process.on('SIGINT', () => stop.abort(130))
process.on('SIGTERM', () => stop.abort(143))
const job = {
  v: 1, type: 'activity', source: 'example.node', id: randomUUID(), seq: 0,
  title: 'Node export', startedAt: new Date().toISOString(), eta: null, action: null
}

function publish(state, progress) {
  job.seq++
  const line = JSON.stringify({ ...job, state, progress, updatedAt: new Date().toISOString() }) + '\n'
  // arrivectl verifies the acknowledgment. Retry the identical snapshot once.
  for (let attempt = 0; attempt < 2; attempt++) {
    const result = spawnSync(cli, ['publish', job.source], {
      input: line, stdio: ['pipe', 'ignore', attempt ? 'inherit' : 'ignore']
    })
    if (result.status === 0) return true
  }
  console.error('Check the Arrive build, running app and source pairing.')
  return false
}

async function run() {
  // The second zero is a heartbeat after preparation, before batch one.
  for (const progress of [0, 0, 0.25, 0.5, 0.75]) {
    if (!publish('running', progress)) return 69
    try {
      await wait(args.includes('--fast') ? 250 : 2000, undefined, { signal: stop.signal })
    } catch (error) {
      if (!stop.signal.aborted) throw error
      publish('cancelled', progress)
      return stop.signal.reason
    }
  }

  if (args.includes('--fail')) return publish('failed', 0.75) ? 1 : 69
  return publish('succeeded', 1) ? 0 : 69
}

process.exitCode = await run()
