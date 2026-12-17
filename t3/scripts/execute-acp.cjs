const {spawnSync} = require('node:child_process')
const {readFileSync} = require('node:fs')
const executePlan = require('./execute-plan.cjs')

function call(name, args) {
  const {T3_ACP_MCP_NODE: node, T3_ACP_MCP_ENTRYPOINT: entry} = process.env
  const result = spawnSync(node, [...(entry ? [entry] : []), 'acp-mcp-call', name, '-'], {
    input: JSON.stringify(args),
    encoding: 'utf8',
    timeout: 45000,
    env: {...process.env, ELECTRON_RUN_AS_NODE: '1'}
  })
  if (result.status !== 0) throw new Error('ACP call failed')
  return JSON.parse(result.stdout)
}

executePlan(JSON.parse(readFileSync(0, 'utf8')), call).then(
  receipt => console.log(JSON.stringify(receipt)),
  error => {
    console.error(JSON.stringify({failedStep: error.failedStep, completed: error.completed, partialLaunch: error.partialLaunch}))
    process.exitCode = 1
  }
)
