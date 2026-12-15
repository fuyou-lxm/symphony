import assert from 'node:assert/strict';
import { test } from 'node:test';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { evaluate } from '../scripts/poweragent-budget.mjs';

function fixture() {
  const ref = 'Acme/PowerAgent#247';
  const url = 'https://github.com/Acme/PowerAgent/issues/247#issuecomment-';
  const runId = 'b'.repeat(64), mergedSha = 'c'.repeat(40), testedSha = 'd'.repeat(40);
  const testId = 'perf.qax.streaming-render';
  const gate = JSON.stringify({ testIds: [testId], mergedSha });
  return {
    claimExitCode: 0, readbackExitCode: 0, claimEventId: 'claim-3',
    leadThreadId: 'original-lead', candidateSha: 'f'.repeat(40),
    testStartedAt: '2026-12-15T07:44:43Z',
    claim: { ref, from: 'Rework', to: 'In Progress', status: 'In Progress', changed: true,
      rework_event_id: 'return-3', project_item_id: 'PVTI_247', rework_created_at: '2026-12-15T14:41:05Z',
      claim_event_id: 'claim-3', test_started_at: '2026-12-15T07:44:43Z' },
    current: { ref, issue_state: 'OPEN', project_item_id: 'PVTI_247', state: 'In Progress',
      status_transition: { id: 'claim-3', status: 'In Progress', previous_status: 'Rework', created_at: '2026-12-15T14:43:40Z' } },
    rounds: { total: 10, phase: 0, exceptionUsed: false },
    workpad: { id: 1, url: url + 1, revision: 'a'.repeat(64),
      body: '## Workpad\n[T3 会话](t3-thread://v2/env/original-lead)\n<!-- findpower-gate:v1 ' + gate + ' -->' },
    failure: { id: 2, html_url: url + 2, created_at: '2026-12-15T14:38:53Z',
      body: '<!-- findpower-rework:v1 runId=' + runId + ' testId=' + testId + ' sha=' + testedSha + ' -->\nFindPower 回归失败，请原 Lead 返修。' },
    evidence: { runId, mergedSha, testedSha, testId, realFailure: true, containsMerge: true,
      risk: 'LOW', reviewDispute: false, comparable: true, progress: 'attributable', newHypothesis: true,
      environment: 'Synthetic case with matched hardware', trend: 'Paired trace A vs B: 25 to 28 FPS',
      gap: '7 FPS below 35', attempts: 'Batch token updates', hypothesis: 'Forced layout per flush',
      experiment: 'Compare layout trace before and after reducing reads', stopWhen: 'No reduction or any regression' },
  };
}

function opinion(input, verdict = 'EXTEND') {
  const { digest, request } = evaluate('prepare', input);
  return { providerInstanceId: 'codex', status: 'completed', reasoningEffort: 'high', executedModel: 'gpt-6.3-astra',
    taskId: 'arbiter-1', childThreadId: 'independent', runtimeMode: 'approval-required', interactionMode: 'plan',
    runCount: 1, toolCalls: 0,
    clientRequestId: request.clientRequestId,
    reply: { digest, recommendation: verdict, rounds: verdict === 'EXTEND' ? 1 : 0, keepThresholds: true,
      rationale: { EXTEND: 'attributable_progress', STOP: 'no_new_hypothesis', HUMAN: 'uncertain' }[verdict] } };
}

function check(mode, input, expected) {
  const answer = evaluate(mode, input);
  assert.equal(answer.mode, 'shadow');
  assert.equal(answer.authorized, false);
  assert.equal(answer.grantedRounds, 0);
  assert.equal(answer.recommendation, expected);
  if (expected) assert.equal(answer.request, undefined);
  return answer;
}

test('one read-only research request at either cap, no model below or beyond it', () => {
  const input = fixture();
  for (const [phase, total] of [[0, 10], [3, 6], [3, 10]]) {
    Object.assign(input.rounds, { phase, total });
    const { request, key, digest } = check('prepare', input);
    assert.deepEqual(request.target, { providerInstanceId: 'codex', model: 'gpt-6.3-astra', options: { reasoningEffort: 'high' } });
    assert.equal(request.role, 'research');
    assert.equal(request.isolation, 'shared');
    assert.equal(request.runtimeMode, 'approval-required');
    assert.equal(request.interactionMode, 'plan');
    for (const heading of ['BRIEF FOR', 'ROLE', 'GOAL', 'CONTEXT', 'DONE WHEN', 'DO NOT', 'RETURN']) {
      assert.ok(request.task.includes(heading));
    }
    assert.equal(request.clientRequestId, 'budget-shadow:' + key);
    assert.ok(request.task.includes(digest));
    assert.ok(request.task.includes(input.evidence.stopWhen));
    assert.deepEqual(check('prepare', input).request, request);
  }
  for (const [phase, total] of [[2, 9], [0, 4]]) {
    Object.assign(input.rounds, { phase, total });
    check('prepare', input, 'SKIP');
  }
  for (const [phase, total] of [[0, null], [4, 8], [0, 11], [3, 2], [-1, 10], [1, 9.5]]) {
    Object.assign(input.rounds, { phase, total });
    check('prepare', input, 'HUMAN');
  }
});

test('all three verdicts require human authorization and replay never asks twice', () => {
  for (const verdict of ['EXTEND', 'STOP', 'HUMAN']) {
    const input = fixture();
    input.response = opinion(input, verdict);
    const answer = check('review', input, verdict);
    input.workpad.body += '\n' + answer.marker;
    check('prepare', input, 'SKIP');
    check('review', input, 'SKIP');
  }
});

test('only the Workpad owner can prepare a request and an existing reply cannot trigger another one', () => {
  const input = fixture();
  const original = input.workpad.body;
  for (const header of ['[T3 会话](thread:original-lead)', 'T3 会话：`original-lead`']) {
    input.workpad.body = original.replace('[T3 会话](t3-thread://v2/env/original-lead)', header);
    assert.ok(check('prepare', input).request);
  }
  input.workpad.body = original + '\nT3 会话：`another-lead`';
  check('prepare', input, 'HUMAN');
  input.workpad.body = original.replace('original-lead', 'original-lead-2');
  check('prepare', input, 'HUMAN');
  input.workpad.body = original;
  input.response = opinion(input);
  check('prepare', input, 'HUMAN');
});

test('budget and evidence failures never reach a model', () => {
  for (const change of [
    x => x.rounds.exceptionUsed = true, x => delete x.rounds.total, x => x.evidence.risk = 'HIGH',
    x => x.evidence.progress = 'unknown', x => x.evidence.reviewDispute = true,
    x => x.evidence.comparable = false, x => delete x.evidence.stopWhen, x => x.evidence.gap = '',
    x => x.evidence.realFailure = false, x => x.evidence.containsMerge = false,
    x => x.evidence.mergedSha = x.candidateSha, x => x.evidence.testedSha = x.candidateSha,
    x => x.evidence.runId = 'a'.repeat(64), x => x.evidence.testId = 'unrelated',
    x => x.workpad.body += '\n' + x.workpad.body, x => x.workpad.body += '\n<!-- t3-budget-shadow:v1 broken -->',
    x => x.workpad.url = 'wrong', x => x.failure.html_url = 'wrong',
    x => x.failure.created_at = '2026-12-14T12:00:00Z', x => x.failure.created_at = '2026-12-16T12:00:00Z',
    x => x.failure.body = x.failure.body.replace('回归失败，请原 Lead 返修。', '连续自动打回已熔断，保持 Test，需人工分诊。'),
  ]) {
    const input = fixture();
    change(input);
    check('prepare', input, 'HUMAN');
  }
  for (const evidence of [{ progress: 'stalled' }, { newHypothesis: false }]) {
    const input = fixture();
    Object.assign(input.evidence, evidence);
    check('prepare', input, 'STOP');
  }
});

test('late or uncertain claims and changed evidence cannot replay a previous opinion', () => {
  for (const change of [
    x => x.current.state = 'In Review', x => x.claim.changed = false, x => delete x.readbackExitCode,
    x => x.claimExitCode = 3, x => x.current.issue_state = 'CLOSED', x => x.current.ref = 'Other/repo#247',
    x => x.current.status_transition.id = 'next-cycle', x => x.current.project_item_id = 'unrelated',
    x => x.current.status_transition.previous_status = 'Todo',
  ]) {
    const input = fixture();
    input.response = opinion(input);
    change(input);
    check('review', input, 'STALE');
  }
  for (const change of [
    x => delete x.response, x => x.response.executedModel = 'gemini-4-carbon', x => x.response.status = 'failed',
    x => x.response.clientRequestId = 'wrong', x => x.response.reasoningEffort = 'low',
    x => x.response.providerInstanceId = 'other', x => x.response.reply.recommendation = 'GRANT',
    x => x.response.reply.rationale = '', x => x.evidence.stopWhen = 'different',
    x => x.candidateSha = 'a'.repeat(40), x => x.claim.rework_event_id = 'new',
    x => x.workpad.revision = 'b'.repeat(64), x => x.leadThreadId = 'other', x => x.rounds.phase = 2,
  ]) {
    const input = fixture();
    input.response = opinion(input);
    change(input);
    check('review', input, 'HUMAN');
  }
});

test('review findings: reject recycled claims, disputed evidence and contradictory answers', () => {
  for (const change of [
    x => x.claimEventId = x.current.status_transition.id = 'later',
    x => delete x.claim.claim_event_id,
    x => x.claim.rework_created_at = 0,
  ]) {
    const input = fixture();
    change(input);
    check('prepare', input, 'STALE');
  }
  for (const change of [
    x => x.workpad.body = x.workpad.body.replace('[T3 会话]', '[Builder]'),
    x => x.workpad.body += '\n[REVIEW-DISPUTE] open',
    x => x.failure.body += '\n' + x.failure.body,
    x => x.failure.body += '\nFindPower 连续自动打回已熔断，保持 Test，需人工分诊。',
    x => x.testStartedAt = 0, x => x.testStartedAt = '2026-12-15T06:00:00Z',
    x => x.failure.created_at = '2026-12-15T09:00:00',
    x => x.workpad.body += '\n<!-- t3-budget-shadow:v1 ' + JSON.stringify({
      issue: x.claim.ref, key: 'e'.repeat(64), grantedRounds: 0 }) + ' -->',
  ]) {
    const input = fixture();
    change(input);
    check('prepare', input, 'HUMAN');
  }
  for (const change of [
    r => delete r.taskId, r => delete r.executedModel, r => r.childThreadId = 'original-lead',
    r => r.runtimeMode = 'full-access', r => r.reply.rounds = 5, r => r.toolCalls = 1,
    r => r.runCount = 2, r => delete r.toolCalls,
    r => r.reply.keepThresholds = false, r => r.reply.threshold = 25,
    r => r.reply.rationale = 'Lower the gate to 25 FPS and take five more rounds',
  ]) {
    const input = fixture();
    input.response = opinion(input);
    change(input.response);
    check('review', input, 'HUMAN');
  }
});

test('prior history binds a complete decision and prevents count rollback under another SHA', () => {
  const input = fixture();
  input.rounds.phase = 3;
  input.response = opinion(input);
  const decision = check('review', input, 'EXTEND');
  assert.match(decision.marker, /attributable_progress/);
  delete input.response;
  input.workpad.body += '\n' + decision.marker;
  const changedRun = structuredClone(input);
  changedRun.failure.body = input.failure.body.replace(input.evidence.runId, '0'.repeat(64));
  changedRun.evidence.runId = '0'.repeat(64);
  assert.equal(check('prepare', changedRun, 'HUMAN').reason, 'conflicting_run');
  input.candidateSha = 'a'.repeat(40);
  input.rounds.total = 3;
  check('prepare', input, 'HUMAN');
  input.rounds.total = 10;
  input.rounds.phase = 1;
  check('prepare', input, 'HUMAN');
  input.rounds.phase = 3;
  const next = decision.marker.replace(decision.key, '9'.repeat(64)).replace('f'.repeat(40), 'e'.repeat(40));
  for (const marker of [next.replace('"total":10', '"total":9'), next.replace('"phase":3', '"phase":1')]) {
    const reversed = structuredClone(input);
    reversed.workpad.body += '\n' + marker;
    assert.equal(check('prepare', reversed, 'HUMAN').reason, 'invalid_history');
  }
  input.workpad.body += '\n' + decision.marker;
  check('prepare', input, 'HUMAN');
});

test('CLI returns JSON through both a linked install directory and a linked script', t => {
  const root = mkdtempSync(join(tmpdir(), 'budget-cli-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const scripts = fileURLToPath(new URL('../scripts/', import.meta.url));
  symlinkSync(scripts, join(root, 'current'), 'dir');
  symlinkSync(join(scripts, 'poweragent-budget.mjs'), join(root, 'adapter.mjs'));
  for (const entry of [join(root, 'current', 'poweragent-budget.mjs'), join(root, 'adapter.mjs')]) {
    const input = fixture();
    const result = spawnSync(process.execPath, [entry, 'prepare'], { input: JSON.stringify(input), encoding: 'utf8' });
    assert.equal(result.status, 0);
    assert.deepEqual(JSON.parse(result.stdout), evaluate('prepare', input));
  }
});

test('process handles bad input without leaking it and cannot apply a recommendation', () => {
  const run = (mode, input) => spawnSync(process.execPath, [fileURLToPath(new URL('../scripts/poweragent-budget.mjs', import.meta.url)), mode],
    { input, encoding: 'utf8' });
  for (const mode of ['apply', 'prepare']) {
    const result = run(mode, mode === 'apply' ? '{}' : 'secret!');
    assert.equal(result.status, 2);
    assert.equal(result.stdout, '');
    assert.doesNotMatch(result.stderr, /secret!/);
  }
  const input = fixture();
  const prepared = JSON.parse(run('prepare', JSON.stringify(input)).stdout);
  assert.deepEqual(prepared, check('prepare', input));
  input.response = opinion(input);
  assert.deepEqual(JSON.parse(run('review', JSON.stringify(input)).stdout), check('review', input, 'EXTEND'));
});
