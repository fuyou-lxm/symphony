import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawn, spawnSync } from 'node:child_process';
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TOKEN = 'ghp-smoke-secret-token';
const PROJECT_ID = 'PVT_smoke_1';
const FIELD_ID = 'PVTSSF_status_1';

const OPTIONS = [
  { id: 'opt-backlog', name: 'Backlog' },
  { id: 'opt-todo', name: 'Todo' },
  { id: 'opt-progress', name: 'In Progress' },
  { id: 'opt-rework', name: 'Rework' },
  { id: 'opt-review', name: 'In Review' },
  { id: 'opt-merging', name: 'Merging' },
  { id: 'opt-test', name: 'Test' },
  { id: 'opt-qa', name: 'QA' },
  { id: 'opt-done', name: 'Done' },
];

const REPO_LABELS = [
  { id: 'L_enh', name: 'enhancement' },
  { id: 'L_agent', name: 'scope:agent' },
  { id: 'L_followup', name: 'triage:follow-up' },
];

const USERS = [{ id: 'U_fuyou', login: 'fuyou-lxm' }];
let nextIssueNumber = 10;
const unattachedIssues = new Map([
  [
    77,
    {
      id: 'I_77',
      number: 77,
      title: '[缺陷][PowerAgent] Unattached smoke issue',
      body: 'Already created externally',
      issueState: 'OPEN',
      status: null,
      statusUpdatedAt: '2026-12-09T07:00:00Z',
      itemId: 'PVTI_77',
      labels: ['bug'],
      assignees: ['fuyou-lxm'],
    },
  ],
]);

const issuesState = new Map([
  [1, { id: 'I_1', number: 1, title: '[缺陷][PC智能问答台账] Ship planner', body: 'Build V3', issueState: 'OPEN', status: 'Todo', statusUpdatedAt: '2026-12-09T04:00:00Z', itemId: 'PVTI_1', assignees: ['fuyou-lxm'] }],
  [2, { id: 'I_2', number: 2, title: 'Rework PR', body: 'Fix review', issueState: 'OPEN', status: 'Rework', statusUpdatedAt: '2026-12-09T05:00:00Z', itemId: 'PVTI_2', assignees: ['RoadRay1999'] }],
  [3, { id: 'I_3', number: 3, title: 'Closed item', body: 'Already closed', issueState: 'CLOSED', status: 'Done', statusUpdatedAt: '2026-12-09T06:00:00Z', itemId: 'PVTI_3', assignees: [] }],
]);

let skipMutationPersist = false;
let mutationsCount = 0;

function toIssueNode(entry, repo = 'Acme/PowerAgent') {
  return {
    __typename: 'Issue',
    id: entry.id,
    number: entry.number,
    title: entry.title,
    body: entry.body,
    url: `https://github.com/${repo}/issues/${entry.number}`,
    state: entry.issueState,
    stateReason: entry.issueState === 'CLOSED' ? 'COMPLETED' : null,
    createdAt: '2026-12-09T01:00:00Z',
    updatedAt: '2026-12-09T02:00:00Z',
    repository: { nameWithOwner: repo },
    assignees: { nodes: (entry.assignees ?? []).map((login) => ({ login })) },
    labels: { pageInfo: { hasNextPage: false }, nodes: [{ name: 'v3' }] },
    blockedBy: { pageInfo: { hasNextPage: false }, nodes: entry.blockedBy ?? [] },
  };
}

const server = createServer((req, res) => {
  let raw = '';
  req.on('data', (chunk) => {
    raw += chunk;
  });
  req.on('end', () => {
    assert.equal(req.headers.authorization, `Bearer ${TOKEN}`);
    assert.equal(req.headers['user-agent'], 'symphony-t3');

    const { query, variables } = JSON.parse(raw);
    let payload;

    if (query.includes('T3ProjectFields')) {
      payload = {
        data: {
          node: {
            __typename: 'ProjectV2',
            id: PROJECT_ID,
            title: 'PowerAgent V3',
            fields: {
              pageInfo: { hasNextPage: false, endCursor: null },
              nodes: [{ __typename: 'ProjectV2SingleSelectField', id: FIELD_ID, name: 'Status', options: OPTIONS }],
            },
          },
        },
      };
    } else if (query.includes('T3ProjectItems')) {
      assert.ok(query.includes('assignees(first: 20)'), 'Expected T3ProjectItems to request assignees');
      const nodes = [
        { id: 'PVTI_draft', fieldValueByName: { name: 'Todo', optionId: 'opt-todo', updatedAt: '2026-12-09T01:00:00Z', field: { id: FIELD_ID } }, content: { __typename: 'DraftIssue' } },
        ...Array.from(issuesState.values()).map((entry) => ({
          id: entry.itemId,
          fieldValueByName: {
            name: entry.status,
            optionId: OPTIONS.find((o) => o.name === entry.status)?.id ?? null,
            updatedAt: entry.statusUpdatedAt,
            field: { id: FIELD_ID },
          },
          content: toIssueNode(entry),
        })),
      ];
      payload = {
        data: {
          node: {
            __typename: 'ProjectV2',
            id: PROJECT_ID,
            items: { pageInfo: { hasNextPage: false, endCursor: null }, nodes },
          },
        },
      };
    } else if (query.includes('T3QAViewer')) {
      payload = { data: { viewer: { login: 'qa-bot' } } };
    } else if (query.includes('T3GetIssue')) {
      assert.ok(query.includes('assignees(first: 20)'), 'Expected T3GetIssue to request assignees');
      const entry = issuesState.get(variables.number);
      const unattached = unattachedIssues.get(variables.number);
      if (variables.number === 99) {
        const node = toIssueNode({ id: 'I_99', number: 99, title: 'Dup', body: '', issueState: 'OPEN' });
        node.projectItems = {
          pageInfo: { hasNextPage: false, endCursor: null },
          nodes: [
            { id: 'PVTI_99a', project: { id: PROJECT_ID }, fieldValueByName: { name: 'Todo', optionId: 'opt-todo', updatedAt: '2026-12-09T01:00:00Z', field: { id: FIELD_ID } } },
            { id: 'PVTI_99b', project: { id: PROJECT_ID }, fieldValueByName: { name: 'Todo', optionId: 'opt-todo', updatedAt: '2026-12-09T01:00:00Z', field: { id: FIELD_ID } } },
          ],
        };
        payload = { data: { repository: { issue: node } } };
      } else if (unattached) {
        const node = toIssueNode(unattached);
        node.labels = { pageInfo: { hasNextPage: false }, nodes: (unattached.labels ?? []).map((name) => ({ name })) };
        node.projectItems = { pageInfo: { hasNextPage: false, endCursor: null }, nodes: [] };
        payload = { data: { repository: { issue: node } } };
      } else if (!entry) {
        payload = { data: { repository: { issue: null } } };
      } else {
        const node = toIssueNode(entry);
        node.timelineItems = { nodes: entry.timelineEvents ?? [] };
        if (entry.labels) {
          node.labels = { pageInfo: { hasNextPage: false }, nodes: entry.labels.map((name) => ({ name })) };
        }
        node.projectItems = {
          pageInfo: { hasNextPage: false, endCursor: null },
          nodes: [
            {
              id: entry.itemId,
              project: { id: PROJECT_ID },
              fieldValueByName: {
                name: entry.status,
                optionId: OPTIONS.find((o) => o.name === entry.status)?.id ?? null,
                updatedAt: entry.statusUpdatedAt,
                field: { id: FIELD_ID },
              },
            },
          ],
        };
        payload = { data: { repository: { issue: node } } };
      }
    } else if (query.includes('T3IssueStatusTimelines')) {
      const nodes = (variables.ids ?? []).map((id) => {
        const entry = Array.from(issuesState.values()).find((e) => e.id === id);
        if (!entry) return null;
        return { id, timelineItems: { nodes: entry.timelineEvents ?? [] } };
      });
      payload = { data: { nodes } };
    } else if (query.includes('T3RepoCreateMetadata')) {
      payload = {
        data: {
          repository: {
            id: 'R_smoke_1',
            labels: { pageInfo: { hasNextPage: false, endCursor: null }, nodes: REPO_LABELS },
          },
        },
      };
    } else if (query.includes('T3UserByLogin')) {
      const user = USERS.find((u) => u.login.toLowerCase() === variables.login.toLowerCase()) ?? null;
      payload = { data: { user } };
    } else if (query.includes('T3CreateIssue')) {
      const num = nextIssueNumber++;
      const labels = (variables.labelIds ?? []).map((id) => REPO_LABELS.find((l) => l.id === id).name);
      const assignees = (variables.assigneeIds ?? []).map((id) => USERS.find((u) => u.id === id).login);
      const created = {
        id: `I_${num}`,
        number: num,
        title: variables.title,
        body: variables.body,
        issueState: 'OPEN',
        status: null,
        statusUpdatedAt: '2026-12-09T08:00:00Z',
        itemId: `PVTI_${num}`,
        labels,
        assignees,
      };
      unattachedIssues.set(num, created);
      payload = {
        data: {
          createIssue: {
            issue: {
              id: created.id,
              number: num,
              title: created.title,
              url: `https://github.com/Acme/PowerAgent/issues/${num}`,
            },
          },
        },
      };
    } else if (query.includes('T3AddProjectItem')) {
      const match = Array.from(unattachedIssues.values()).find((e) => e.id === variables.contentId);
      if (!match) {
        payload = { data: { addProjectV2ItemById: { item: null } } };
      } else {
        unattachedIssues.delete(match.number);
        issuesState.set(match.number, match);
        payload = { data: { addProjectV2ItemById: { item: { id: match.itemId } } } };
      }
    } else if (query.includes('T3UpdateStatus')) {
      mutationsCount += 1;
      if (!skipMutationPersist) {
        const opt = OPTIONS.find((o) => o.id === variables.optionId);
        for (const entry of issuesState.values()) {
          if (entry.itemId === variables.itemId && opt) {
            if (entry.status === 'Rework' && opt.name === 'In Progress' && entry.timelineEvents?.[0]?.id === 'return-2') {
              entry.statusUpdatedAt = '2026-12-09T13:02:00Z';
              entry.timelineEvents.unshift({id: 'claim-2', project: { id: PROJECT_ID }, createdAt: entry.statusUpdatedAt,
                previousStatus: 'Rework', status: opt.name});
            }
            entry.status = opt.name;
          }
        }
      }
      payload = { data: { updateProjectV2ItemFieldValue: { projectV2Item: { id: variables.itemId } } } };
    } else {
      payload = { errors: [{ message: 'Unknown GraphQL operation' }] };
    }

    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify(payload));
  });
});

await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const endpoint = `http://127.0.0.1:${server.address().port}/graphql`;
const dir = await mkdtemp(join(tmpdir(), 'symphony-t3-smoke-'));

try {
  const workflowPath = join(dir, 'WORKFLOW.md');
  const filteredWorkflowPath = join(dir, 'FILTERED_WORKFLOW.md');
  const badPromptWorkflowPath = join(dir, 'BAD_PROMPT.md');
  const threadsPath = join(dir, 'threads.json');

  await writeFile(
    workflowPath,
    `---
t3:
  repository: Acme/PowerAgent
  project_id: ${PROJECT_ID}
  endpoint: ${endpoint}
  base_ref: origin/master
  model_selection:
    provider: codex
    model: gpt-5.4
    instance_id: inst-smoke
    options:
      reasoningEffort: high
  max_concurrent_agents: 2
  states:
    dispatch: [Todo]
    in_progress: [In Progress]
    resume: [Rework]
    hold: [In Review, Test]
    terminal: [Done]
---
Run lead skill on {{ issue.url }} ({{ issue.identifier }}) attempt={{ attempt }}
`
  );

  await writeFile(
    filteredWorkflowPath,
    `---
t3:
  repository: Acme/PowerAgent
  project_id: ${PROJECT_ID}
  t3_project_id: proj-komp-smoke
  thread_title_prefix: K
  assignees: [FUYOU-LXM]
  exclude_labels: [triage:follow-up]
  endpoint: ${endpoint}
  base_ref: origin/master
  max_concurrent_agents: 3
  states:
    dispatch: [Todo]
    in_progress: [In Progress]
    resume: [Rework]
    hold: [In Review, Test]
    terminal: [Done]
---
Run filtered lead skill on {{ issue.url }} ({{ issue.identifier }})
`
  );

  await writeFile(
    badPromptWorkflowPath,
    `---
t3:
  repository: Acme/PowerAgent
  project_id: ${PROJECT_ID}
  endpoint: ${endpoint}
  states:
    dispatch: [Todo]
---
Broken {{ missing_var }}
`
  );

  async function runCli(args, stdinText) {
    const child = spawn('./symphony-t3', args, {
      env: {
        ...process.env,
        GITHUB_TOKEN: TOKEN,
        ERL_FLAGS: '+S 2:2',
      },
    });

    if (stdinText !== undefined) {
      child.stdin.end(stdinText);
    }

    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (chunk) => {
      stdout += chunk;
    });
    child.stderr.on('data', (chunk) => {
      stderr += chunk;
    });
    const code = await new Promise((resolve) => child.on('close', resolve));

    const trimmed = stdout.trim();
    const lines = trimmed.split('\n');
    assert.equal(lines.length, 1, `Expected single-line JSON stdout, got: ${stdout}`);
    assert.ok(!stdout.includes(TOKEN), 'Token leaked to stdout');
    assert.ok(!stderr.includes(TOKEN), 'Token leaked to stderr');

    return { code, body: JSON.parse(trimmed), stderr };
  }

  const help = await runCli(['-h']);
  assert.equal(help.code, 0);
  assert.equal(help.body.ok, true);
  assert.ok(help.body.data.commands.includes('plan --threads <path|-> [--qa-inbox <dir>]'));
  assert.ok(help.body.data.commands.some((cmd) => cmd.startsWith('issue create ')));
  assert.ok(help.body.data.commands.includes('issue enroll <ref> --status <state>'));

  const doctor = await runCli([`--workflow=${workflowPath}`, 'doctor']);
  assert.equal(doctor.code, 0);
  assert.equal(doctor.body.ok, true);
  assert.deepEqual(doctor.body.data.runtime, {
    symphony_started: false,
    phoenix_started: false,
    orchestrator_started: false,
  });
  assert.equal(doctor.body.data.project_id, PROJECT_ID);
  assert.equal(doctor.body.data.t3_project_id, null);
  assert.equal(doctor.body.data.thread_title_prefix, null);
  assert.equal(doctor.body.data.assignees, null);
  assert.equal(doctor.body.data.exclude_labels, null);
  assert.equal(doctor.body.data.status_field_id, FIELD_ID);

  const filteredDoctor = await runCli([`--workflow=${filteredWorkflowPath}`, 'doctor']);
  assert.equal(filteredDoctor.code, 0);
  assert.equal(filteredDoctor.body.data.t3_project_id, 'proj-komp-smoke');
  assert.equal(filteredDoctor.body.data.thread_title_prefix, 'K');
  assert.deepEqual(filteredDoctor.body.data.assignees, ['FUYOU-LXM']);
  assert.deepEqual(filteredDoctor.body.data.exclude_labels, ['triage:follow-up']);

  const openList = await runCli(['--workflow', workflowPath, 'issues', 'list']);
  assert.equal(openList.code, 0);
  assert.deepEqual(
    openList.body.data.map((i) => i.number),
    [1, 2]
  );
  assert.deepEqual(openList.body.data[0].assignees, ['fuyou-lxm']);
  assert.deepEqual(openList.body.data[1].assignees, ['RoadRay1999']);

  const gotIssue1 = await runCli(['--workflow', workflowPath, 'issues', 'get', 'Acme/PowerAgent#1']);
  assert.equal(gotIssue1.code, 0);
  assert.deepEqual(gotIssue1.body.data.assignees, ['fuyou-lxm']);

  const allList = await runCli(['--workflow', workflowPath, 'issues', 'list', '--all']);
  assert.equal(allList.code, 0);
  assert.deepEqual(
    allList.body.data.map((i) => i.number),
    [1, 2, 3]
  );

  const nativeThreadList = JSON.stringify({
    currentThreadId: 'thread-orchestrator',
    threads: [
      {
        threadId: 'thread-orchestrator',
        status: 'running',
        title: '[Acme/PowerAgent#1] Orchestrator self',
        updatedAt: '2026-12-09T07:00:00.000Z',
      },
      {
        threadId: 'thread-chat-blocker',
        managed: false,
        status: 'completed',
        title: 'User discussion filing #1',
        issues: [{ scope: 'Acme/PowerAgent', key: '1', url: 'https://github.com/Acme/PowerAgent/issues/1' }],
        updatedAt: '2026-12-09T04:15:00.000Z',
      },
      {
        threadId: 'thread-2',
        managed: true,
        status: 'completed',
        issue_ref: 'Acme/PowerAgent#2',
        title: '#2 · Rework PR',
        issues: [
          { scope: 'Acme/PowerAgent', key: '2', url: 'https://github.com/Acme/PowerAgent/issues/2' },
          { scope: 'Acme/PowerAgent', key: '1', url: 'https://github.com/Acme/PowerAgent/issues/1' },
        ],
        updatedAt: '2026-12-09T04:30:00.000Z',
      },
      {
        threadId: 'thread-3',
        managed: true,
        status: 'idle',
        title: 'Manually renamed closed thread',
        issues: [{ scope: 'Acme/PowerAgent', key: '3' }],
        updatedAt: '2026-12-09T05:00:00.000Z',
      },
    ],
  });

  const plan1 = await runCli(['--workflow', workflowPath, 'plan', '--threads', '-'], nativeThreadList);
  assert.equal(plan1.code, 0);
  assert.deepEqual(
    plan1.body.data.actions.map((a) => `${a.action}:${a.issue_ref}`),
    ['release:Acme/PowerAgent#3', 'resume:Acme/PowerAgent#2', 'dispatch:Acme/PowerAgent#1']
  );
  assert.deepEqual(plan1.body.data.actions[0].tool_calls, [
    { tool: 't3_thread_organize', arguments: { threadId: 'thread-3', action: 'archive' } },
  ]);
  assert.equal(plan1.body.data.actions[1].client_request_id, 'resume:Acme/PowerAgent#2:2026-12-09T05:00:00Z');
  assert.equal(plan1.body.data.actions[1].tool_calls[0].tool, 't3_thread_send');
  assert.ok(
    plan1.body.data.actions[1].tool_calls[0].arguments.message.includes(`--workflow "${workflowPath}"`),
    'Expected resume message to include expanded --workflow path'
  );
  assert.equal(plan1.body.data.actions[2].launch_title, '[Acme/PowerAgent#1]');
  assert.equal(plan1.body.data.actions[2].title, '#1 · Ship planner');
  assert.equal(plan1.body.data.actions[2].client_request_id, 'Acme/PowerAgent#1:2026-12-09T04:00:00Z');
  assert.equal(plan1.body.data.actions[2].tool_calls.length, 5);
  assert.equal(plan1.body.data.actions[2].tool_calls[0].tool, 't3_thread_launch');
  assert.equal(plan1.body.data.actions[2].tool_calls[0].arguments.title, '[Acme/PowerAgent#1]');
  assert.match(plan1.body.data.actions[2].tool_calls[0].arguments.message, /Acme\/PowerAgent#1/);
  assert.deepEqual(plan1.body.data.actions[2].tool_calls[0].arguments.workspaceStrategy, {
    type: 'worktree',
    startFromOrigin: true,
    baseRef: 'origin/master',
  });
  assert.deepEqual(plan1.body.data.actions[2].tool_calls[0].arguments.modelSelection, {
    provider: 'codex',
    model: 'gpt-5.4',
    instanceId: 'inst-smoke',
    options: { reasoningEffort: 'high' },
  });
  assert.deepEqual(plan1.body.data.actions[2].tool_calls[1], {
    tool: 'link_issue',
    arguments: { threadId: '$launched.threadId', url: 'https://github.com/Acme/PowerAgent/issues/1' },
  });
  assert.deepEqual(plan1.body.data.actions[2].tool_calls[2], {
    tool: 't3_thread_update',
    arguments: {
      threadId: '$launched.threadId',
      action: 'rename',
      title: '#1 · Ship planner',
      clientRequestId: 'rename:Acme/PowerAgent#1:2026-12-09T04:00:00Z',
    },
  });
  assert.deepEqual(plan1.body.data.actions[2].tool_calls[3], {
    tool: 't3_thread_group',
    arguments: {
      threadId: '$launched.threadId',
      action: 'ungroup',
    },
  });
  assert.deepEqual(plan1.body.data.actions[2].tool_calls[4], {
    tool: 't3_thread_organize',
    arguments: {
      threadId: '$launched.threadId',
      action: 'unpin',
    },
  });
  assert.equal('projectId' in plan1.body.data.actions[2].tool_calls[0].arguments, false);
  assert.equal('projectId' in plan1.body.data.actions[2].tool_calls[1].arguments, false);
  assert.equal('projectId' in plan1.body.data.actions[2].tool_calls[2].arguments, false);

  const filteredThreadsPayload = JSON.stringify({
    currentThreadId: 'thread-orchestrator',
    threads: [
      {
        threadId: 'thread-2-err',
        managed: true,
        issues: [{ scope: 'Acme/PowerAgent', key: '2' }],
        status: 'failed',
        title: '[Acme/PowerAgent#2] Teammate errored thread still reported',
        updatedAt: '2026-12-09T04:30:00.000Z',
      },
      {
        threadId: 'thread-3',
        managed: true,
        status: 'idle',
        issueRef: 'https://github.com/Acme/PowerAgent/issues/3',
        issues: [{ scope: 'Acme/PowerAgent', key: '3' }],
        updatedAt: '2026-12-09T05:00:00.000Z',
      },
    ],
  });

  issuesState.set(4, {
    id: 'I_4',
    number: 4,
    title: 'Teammate Todo',
    body: 'Not mine',
    issueState: 'OPEN',
    status: 'Todo',
    statusUpdatedAt: '2026-12-09T04:10:00Z',
    itemId: 'PVTI_4',
    assignees: ['other-teammate'],
  });
  issuesState.set(5, {
    id: 'I_5',
    number: 5,
    title: 'Teammate Rework missing thread',
    body: 'Not mine',
    issueState: 'OPEN',
    status: 'Rework',
    statusUpdatedAt: '2026-12-09T04:20:00Z',
    itemId: 'PVTI_5',
    assignees: ['other-teammate'],
  });

  const filteredPlan = await runCli(
    ['--workflow', filteredWorkflowPath, 'plan', '--threads', '-'],
    filteredThreadsPayload
  );
  assert.equal(filteredPlan.code, 0);
  assert.deepEqual(
    filteredPlan.body.data.actions.map((a) => `${a.action}:${a.issue_ref}:${a.reason ?? ''}`),
    ['release:Acme/PowerAgent#3:issue_closed', 'report:Acme/PowerAgent#2:thread_error', 'dispatch:Acme/PowerAgent#1:']
  );
  assert.equal(filteredPlan.body.data.actions[2].launch_title, '[Acme/PowerAgent#1]');
  assert.equal(filteredPlan.body.data.actions[2].title, 'K-1 · Ship planner');
  assert.equal(filteredPlan.body.data.actions[2].tool_calls[0].arguments.title, '[Acme/PowerAgent#1]');
  assert.equal(filteredPlan.body.data.actions[2].tool_calls[0].arguments.projectId, 'proj-komp-smoke');
  assert.deepEqual(filteredPlan.body.data.actions[2].tool_calls[1], {
    tool: 'link_issue',
    arguments: {
      threadId: '$launched.threadId',
      url: 'https://github.com/Acme/PowerAgent/issues/1',
      projectId: 'proj-komp-smoke',
    },
  });
  assert.deepEqual(filteredPlan.body.data.actions[2].tool_calls[2], {
    tool: 't3_thread_update',
    arguments: {
      threadId: '$launched.threadId',
      action: 'rename',
      title: 'K-1 · Ship planner',
      clientRequestId: 'rename:Acme/PowerAgent#1:2026-12-09T04:00:00Z',
    },
  });

  issuesState.delete(4);
  issuesState.delete(5);

  const unclaimedPayload = JSON.stringify({
    currentThreadId: 'thread-orchestrator',
    threads: [
      {
        threadId: 'thread-2',
        managed: true,
        status: 'idle',
        title: '[Acme/PowerAgent#2] Rework PR',
        issues: [{ scope: 'Acme/PowerAgent', key: '2' }],
        updatedAt: '2026-12-09T05:30:00.000Z',
      },
      {
        threadId: 'thread-3',
        managed: true,
        status: 'archived',
        issueRef: 'Acme/PowerAgent#3',
        issues: [{ scope: 'Acme/PowerAgent', key: '3' }],
      },
    ],
  });

  const planUnclaimed = await runCli(['--workflow', workflowPath, 'plan', '--threads', '-'], unclaimedPayload);
  assert.equal(planUnclaimed.code, 0);
  assert.deepEqual(
    planUnclaimed.body.data.actions.map((a) => `${a.action}:${a.issue_ref}:${a.reason ?? ''}`),
    ['report:Acme/PowerAgent#2:resume_unclaimed', 'dispatch:Acme/PowerAgent#1:']
  );
  assert.deepEqual(planUnclaimed.body.data.actions[0].tool_calls, []);

  const conflictPayload = JSON.stringify({
    currentThreadId: 'thread-orchestrator',
    threads: [
      {
        threadId: 'thread-2-unlinked',
        managed: true,
        status: 'idle',
        title: '#2 · Rework PR',
        issueRef: 'Acme/PowerAgent#2',
        issues: [],
      },
    ],
  });

  const planConflict = await runCli(['--workflow', workflowPath, 'plan', '--threads', '-'], conflictPayload);
  assert.equal(planConflict.code, 0);
  assert.deepEqual(
    planConflict.body.data.actions.map((a) => `${a.action}:${a.issue_ref}:${a.reason ?? ''}`),
    ['report:Acme/PowerAgent#2:binding_conflict', 'dispatch:Acme/PowerAgent#1:']
  );
  assert.deepEqual(planConflict.body.data.actions[0].tool_calls, []);

  const badPromptPlan = await runCli(['--workflow', badPromptWorkflowPath, 'plan', '--threads', '-'], '[]');
  assert.equal(badPromptPlan.code, 2);
  assert.equal(badPromptPlan.body.error.code, 'invalid_config');

  const prompt1 = await runCli(['--workflow', workflowPath, 'prompt', 'Acme/PowerAgent#1']);
  assert.equal(prompt1.code, 0);
  assert.match(prompt1.body.data.prompt, /https:\/\/github\.com\/Acme\/PowerAgent\/issues\/1/);

  const prompt2 = await runCli(['--workflow', workflowPath, 'prompt', 'Acme/PowerAgent#1', '--attempt', '2']);
  assert.equal(prompt2.code, 0);
  assert.match(prompt2.body.data.prompt, /attempt=2/);

  const setStatus = await runCli([
    '--workflow',
    workflowPath,
    'issue',
    'status',
    'Acme/PowerAgent#1',
    '--from',
    'Todo',
    '--to',
    'In Progress',
  ]);
  assert.equal(setStatus.code, 0);
  assert.equal(setStatus.body.data.changed, true);
  assert.equal(setStatus.body.data.status, 'In Progress');
  assert.equal(mutationsCount, 1);

  const setIdempotent = await runCli([
    '--workflow',
    workflowPath,
    'issue',
    'status',
    'Acme/PowerAgent#1',
    '--from',
    'Todo',
    '--to',
    'In Progress',
  ]);
  assert.equal(setIdempotent.code, 0);
  assert.equal(setIdempotent.body.data.changed, false);
  assert.equal(mutationsCount, 1);

  await writeFile(
    threadsPath,
    JSON.stringify([
      { thread_id: 'thread-1', managed: true, status: 'waiting', title: '#1 · Ship planner', issues: [{ scope: 'Acme/PowerAgent', key: '1' }] },
      {
        thread_id: 'thread-2',
        managed: true,
        status: 'queued',
        title: 'K-2 · Rework PR',
        issues: [{ scope: 'Acme/PowerAgent', key: '2', url: 'https://github.com/Acme/PowerAgent/issues/2' }],
      },
      { thread_id: 'thread-3', status: 'archived', issue_ref: 'Acme/PowerAgent#3' },
    ])
  );

  const plan2 = await runCli(['--workflow', workflowPath, 'plan', '--threads', threadsPath]);
  assert.equal(plan2.code, 0);
  assert.deepEqual(plan2.body.data.actions, []);
  assert.equal(plan2.body.data.summary.dispatched, 0);
  assert.equal(plan2.body.data.summary.running, 2);

  const conflict = await runCli([
    '--workflow',
    workflowPath,
    'issue',
    'status',
    'Acme/PowerAgent#1',
    '--from',
    'Todo',
    '--to',
    'In Review',
  ]);
  assert.equal(conflict.code, 3);
  assert.equal(conflict.body.error.code, 'state_conflict');

  const missing = await runCli(['--workflow', workflowPath, 'issues', 'get', 'Acme/PowerAgent#404']);
  assert.equal(missing.code, 4);
  assert.equal(missing.body.error.code, 'not_found');

  const closed = await runCli([
    '--workflow',
    workflowPath,
    'issue',
    'status',
    'Acme/PowerAgent#3',
    '--from',
    'Done',
    '--to',
    'Todo',
  ]);
  assert.equal(closed.code, 5);
  assert.equal(closed.body.error.code, 'issue_closed');

  const disallowed = await runCli([
    '--workflow',
    workflowPath,
    'issue',
    'status',
    'Acme/PowerAgent#1',
    '--from',
    'In Progress',
    '--to',
    'Bogus',
  ]);
  assert.equal(disallowed.code, 5);
  assert.equal(disallowed.body.error.code, 'transition_not_allowed');

  const ambiguous = await runCli(['--workflow', workflowPath, 'issues', 'get', 'Acme/PowerAgent#99']);
  assert.equal(ambiguous.code, 6);
  assert.equal(ambiguous.body.error.code, 'ambiguous_binding');

  const usage = await runCli(['--workflow', workflowPath, 'bogus']);
  assert.equal(usage.code, 2);
  assert.equal(usage.body.error.code, 'usage');

  const createdIssue = await runCli(
    [
      '--workflow',
      filteredWorkflowPath,
      'issue',
      'create',
      '--title',
      '[改进][PowerAgent] 补齐手工会话收口纳管',
      '--body-file',
      '-',
      '--status',
      'In Review',
      '--assignee',
      'fuyou-lxm',
      '--label',
      'enhancement',
      '--label',
      'scope:agent',
      '--label',
      'triage:follow-up',
    ],
    '## 问题与背景\nSmoke body.'
  );
  assert.equal(createdIssue.code, 0);
  assert.equal(createdIssue.body.data.ref, 'Acme/PowerAgent#10');
  assert.equal(createdIssue.body.data.short_title, 'K-10 · 补齐手工会话收口纳管');
  assert.equal(createdIssue.body.data.status, 'In Review');
  assert.equal(createdIssue.body.data.enrolled, true);
  assert.deepEqual(createdIssue.body.data.labels, ['enhancement', 'scope:agent', 'triage:follow-up']);
  assert.deepEqual(createdIssue.body.data.assignees, ['fuyou-lxm']);

  const freshEnrolled = await runCli([
    '--workflow',
    filteredWorkflowPath,
    'issue',
    'enroll',
    'Acme/PowerAgent#77',
    '--status',
    'In Review',
  ]);
  assert.equal(freshEnrolled.code, 0);
  assert.equal(freshEnrolled.body.data.status, 'In Review');
  assert.equal(freshEnrolled.body.data.enrolled, true);
  assert.equal(freshEnrolled.body.data.short_title, 'K-77 · Unattached smoke issue');

  const closedEnroll = await runCli([
    '--workflow',
    filteredWorkflowPath,
    'issue',
    'enroll',
    'Acme/PowerAgent#3',
    '--status',
    'Todo',
  ]);
  assert.equal(closedEnroll.code, 5);
  assert.equal(closedEnroll.body.error.code, 'issue_closed');

  const reEnrolled = await runCli([
    '--workflow',
    filteredWorkflowPath,
    'issue',
    'enroll',
    'Acme/PowerAgent#10',
    '--status',
    'Test',
  ]);
  assert.equal(reEnrolled.code, 0);
  assert.equal(reEnrolled.body.data.status, 'Test');
  assert.equal(reEnrolled.body.data.enrolled, false);
  assert.equal(reEnrolled.body.data.short_title, 'K-10 · 补齐手工会话收口纳管');

  const idempotentEnroll = await runCli([
    '--workflow',
    filteredWorkflowPath,
    'issue',
    'enroll',
    'Acme/PowerAgent#10',
    '--status',
    'Test',
  ]);
  assert.equal(idempotentEnroll.code, 0);
  assert.equal(idempotentEnroll.body.data.status, 'Test');
  assert.equal(idempotentEnroll.body.data.enrolled, false);

  const blockedTerminal = await runCli([
    '--workflow',
    workflowPath,
    'issue',
    'status',
    'Acme/PowerAgent#1',
    '--from',
    'Test',
    '--to',
    'Done',
  ]);
  assert.equal(blockedTerminal.code, 5);
  assert.equal(blockedTerminal.body.error.code, 'transition_not_allowed');

  skipMutationPersist = true;
  const mismatch = await runCli([
    '--workflow',
    workflowPath,
    'issue',
    'status',
    'Acme/PowerAgent#1',
    '--from',
    'In Progress',
    '--to',
    'In Review',
  ]);
  assert.equal(mismatch.code, 1);
  assert.equal(mismatch.body.error.code, 'readback_mismatch');

  // Multi-worker pool smoke test (ming 5 + kang 2 with preference + overflow + remote environmentId)
  skipMutationPersist = false;
  const multiWorkerPath = join(dir, 'MULTI_WORKER_WORKFLOW.md');
  await writeFile(
    multiWorkerPath,
    `---
t3:
  repository: Acme/PowerAgent
  project_id: ${PROJECT_ID}
  thread_title_prefix: K
  endpoint: ${endpoint}
  base_ref: origin/master
  workers:
    - id: ming
      t3_project_id: proj-ming
      max_concurrent_agents: 2
      model_selection:
        provider: antigravity
        model: gemini-4-neon
    - id: kang
      environment_id: env-kang-smoke
      t3_project_id: proj-kang
      max_concurrent_agents: 2
      cli_path: /Users/kang/.local/bin/symphony-t3
      workflow_path: /Users/kang/.config/symphony-t3/poweragent/WORKFLOW.md
      model_selection:
        provider: codex
        model: gpt-6.2-sol
  states:
    dispatch: [Todo]
    in_progress: [In Progress]
    resume: [Rework]
    hold: [In Review, Test]
    terminal: [Done]
---
Work on {{ issue.identifier }}
`
  );

  issuesState.set(20, {
    id: 'I_20',
    number: 20,
    title: 'Kang preferred task',
    body: 'For kang',
    issueState: 'OPEN',
    status: 'Todo',
    statusUpdatedAt: '2026-12-09T09:00:00Z',
    itemId: 'PVTI_20',
    assignees: ['roadray1999'],
  });
  issuesState.set(21, {
    id: 'I_21',
    number: 21,
    title: 'Blocked by open prerequisite',
    body: 'Wait for #20',
    issueState: 'OPEN',
    status: 'Todo',
    statusUpdatedAt: '2026-12-09T09:05:00Z',
    itemId: 'PVTI_21',
    assignees: ['fuyou-lxm'],
    blockedBy: [{ number: 20, state: 'OPEN', repository: { nameWithOwner: 'Acme/PowerAgent' } }],
  });

  const mwPlan = await runCli(
    ['--workflow', multiWorkerPath, 'plan', '--threads', '-'],
    JSON.stringify({
      currentThreadId: 't-orch',
      unavailableWorkers: [],
      threads: [
        {
          threadId: 't-1-ming',
          worker: 'ming',
          managed: true,
          status: 'completed',
          title: 'K-1 · Idle In Progress',
          issue_ref: 'Acme/PowerAgent#1',
          issues: [{ scope: 'Acme/PowerAgent', key: '1' }],
        },
      ],
    })
  );
  assert.equal(mwPlan.code, 0);
  const dispatch20 = mwPlan.body.data.actions.find(
    (a) => a.action === 'dispatch' && a.issue_ref === 'Acme/PowerAgent#20'
  );
  assert.equal(dispatch20.worker, 'kang');
  assert.equal(dispatch20.tool_calls.length, 4);
  assert.equal(dispatch20.tool_calls[0].arguments.environmentId, 'env-kang-smoke');
  assert.equal(dispatch20.tool_calls[0].arguments.projectId, 'proj-kang');
  assert.equal(dispatch20.tool_calls[1].tool, 't3_thread_update');
  assert.equal(dispatch20.tool_calls[1].arguments.environmentId, 'env-kang-smoke');
  assert.deepEqual(dispatch20.tool_calls[2], {
    tool: 't3_thread_group',
    arguments: { threadId: '$launched.threadId', action: 'ungroup', environmentId: 'env-kang-smoke' },
  });
  assert.deepEqual(dispatch20.tool_calls[3], {
    tool: 't3_thread_organize',
    arguments: { threadId: '$launched.threadId', action: 'unpin', environmentId: 'env-kang-smoke' },
  });
  assert.equal(mwPlan.body.data.summary.workers[0].id, 'ming');
  assert.equal(mwPlan.body.data.summary.workers[0].used, 1);
  assert.equal(mwPlan.body.data.summary.workers[1].id, 'kang');
  assert.equal(
    mwPlan.body.data.actions.some((a) => a.issue_ref === 'Acme/PowerAgent#21'),
    false,
    'Blocked Todo issue #21 must not be dispatched while blocker #20 is OPEN'
  );
  const mergingWorkflowPath = join(dir, 'MERGING_WORKFLOW.md');
  await writeFile(mergingWorkflowPath, `---
t3:
  repository: Acme/PowerAgent
  project_id: ${PROJECT_ID}
  endpoint: ${endpoint}
  max_concurrent_agents: 10
  states:
    dispatch: [Todo]
    in_progress: [In Progress]
    resume: [Rework]
    merging: [Merging]
    hold: [In Review, Test]
    terminal: [Done]
---
Work on {{ issue.identifier }}
`);
  const beforeMergingWrites = mutationsCount;
  for (const args of [
    ['issue', 'status', 'Acme/PowerAgent#1', '--from', 'Todo', '--to', 'Merging'],
    ['issue', 'status', 'Acme/PowerAgent#1', '--from', 'Test', '--to', 'Merging'],
    ['issue', 'status', 'Acme/PowerAgent#1', '--from', 'Merging', '--to', 'Rework'],
    ['issue', 'status', 'Acme/PowerAgent#1', '--from', 'Merging', '--to', 'In Progress'],
    ['issue', 'enroll', 'Acme/PowerAgent#77', '--status', ' merging '],
    ['issue', 'create', '--title', 'Must not create', '--body', 'Synthetic', '--status', 'MERGING'],
    ['issue', 'status', 'Acme/PowerAgent#1', '--from', 'In Review', '--to', ' test '],
    ['issue', 'enroll', 'Acme/PowerAgent#77', '--status', 'TEST'],
    ['issue', 'create', '--title', 'Must not bypass', '--body', 'Synthetic', '--status', 'Test'],
    ['issue', 'enroll', 'Acme/PowerAgent#77', '--status', 'Done'],
    ['issue', 'create', '--title', 'Must not bypass Done', '--body', 'Synthetic', '--status', 'Done'],
    ['issue', 'enroll', 'Acme/PowerAgent#10', '--status', 'Todo'],
  ]) {
    const denied = await runCli(['--workflow', mergingWorkflowPath, ...args]);
    assert.equal(denied.code, 5);
    assert.equal(denied.body.error.code, 'transition_not_allowed');
  }
  assert.equal(mutationsCount, beforeMergingWrites);
  const mergingNumbers = [80, 81];
  for (const number of mergingNumbers) {
    issuesState.set(number, { id: `I_${number}`, number, title: 'Merge candidate', body: 'Synthetic',
      issueState: 'OPEN', status: 'Merging', statusUpdatedAt: `2026-12-09T${number === 80 ? '10' : '11'}:00:00Z`,
      itemId: `PVTI_${number}`, assignees: [] });
  }
  const mergeThreads = mergingNumbers.map((number) => ({ threadId: `lead-${number}`, managed: true,
    issue_ref: `Acme/PowerAgent#${number}`, issues: [{ scope: 'Acme/PowerAgent', key: `${number}` }],
    status: 'idle', updatedAt: '2026-12-09T09:00:00Z' }));
  const mergePlan = await runCli(['--workflow', mergingWorkflowPath, 'plan', '--threads', '-'], JSON.stringify(mergeThreads));
  assert.equal(mergePlan.code, 0);
  const merges = mergePlan.body.data.actions.filter((action) => action.phase === 'merging');
  assert.equal(merges.length, 1);
  assert.equal(merges[0].thread_id, 'lead-80');
  assert.equal(merges[0].tool_calls[0].tool, 't3_thread_send');
  assert.equal(merges[0].tool_calls[0].arguments.clientRequestId, 'merge:Acme/PowerAgent#80:2026-12-09T10:00:00Z');
  assert.match(merges[0].tool_calls[0].arguments.message, /WORKFLOW.md Merging contract/);
  mergeThreads[1].updatedAt = '2026-12-09T11:30:00Z';
  const uncertainPlan = await runCli(['--workflow', mergingWorkflowPath, 'plan', '--threads', '-'], JSON.stringify(mergeThreads));
  assert.equal(uncertainPlan.code, 0);
  assert.equal(uncertainPlan.body.data.actions.some((action) => action.phase === 'merging'), false);
  assert.ok(uncertainPlan.body.data.actions.some((action) => action.reason === 'merging_outcome_pending' && action.issue_ref === 'Acme/PowerAgent#81'));
  mergeThreads[1].last_merging_wake_at = null;
  const selfEnqueuedPlan = await runCli(['--workflow', mergingWorkflowPath, 'plan', '--threads', '-'], JSON.stringify(mergeThreads));
  assert.equal(selfEnqueuedPlan.code, 0);
  assert.equal(selfEnqueuedPlan.body.data.actions.filter((action) => action.phase === 'merging').length, 1);
  assert.equal(mutationsCount, beforeMergingWrites);

  const qaPath = join(dir, 'QA.md');
  const qaWorkflow = (await readFile(mergingWorkflowPath, 'utf8'))
    .replace('hold: [In Review, Test]', 'hold: [In Review, Test, QA]')
    .replace('  states:', '  qa_rework_login: qa-bot\n  states:');
  await writeFile(qaPath, qaWorkflow);
  // Use a synthetic #248. No live credentials, T3 sends or Project writes.
  issuesState.delete(80);
  const qa = { id: 'I_248', number: 248, title: 'Pilot', body: 'Synthetic', issueState: 'OPEN',
    itemId: 'PVTI_248', assignees: [], status: 'Test', statusUpdatedAt: '2026-12-09T12:00:00Z' };
  const recordEvent = (previousStatus, id) => {
    qa.timelineEvents = [{ id, project: { id: PROJECT_ID }, createdAt: qa.statusUpdatedAt, previousStatus, status: qa.status }];
  };
  recordEvent('Merging', 'test-1');
  issuesState.set(248, qa);
  const pilot = { threadId: 'lead-248', managed: true, issue_ref: 'Acme/PowerAgent#248',
    issues: [{ scope: 'Acme/PowerAgent', key: '248' }], status: 'completed', activeRunId: null,
    pendingRequestCount: 0, updatedAt: '2026-12-09T12:00:01Z' };
  mergeThreads[0] = pilot;
  const change = (from, to, id, ...extra) => runCli(['--workflow', qaPath, 'issue', 'status', 'Acme/PowerAgent#248',
    '--from', from, '--to', to, '--from-event', id, ...extra]);
  assert.equal((await change('Test', 'QA', 'test-0')).code, 3);
  assert.equal((await change('Test', 'QA', 'test-1')).code, 5);
  const mergedSha = 'a'.repeat(40);
  const plan = { schemaVersion: 1, issueRef: 'Acme/PowerAgent#248', testEventId: 'test-1', mergedSha,
    projectItemId: qa.itemId, projectId: PROJECT_ID, leadThreadId: pilot.threadId,
    instanceId: 'staging', cases: [{ id: 'send', required: true, level: 'business' }] };
  const runtime = { environment: 'real', testEventId: 'test-1', outcome: 'PASS', instanceId: 'staging', deployedSha: mergedSha, runId: 'run-1',
    startedAt: '2026-12-09T12:00:01Z', finishedAt: '2026-12-09T12:03:02Z' };
  const artifacts = [];
  for (const [path, value] of [['plan.json', plan], ['runtime.json', runtime], ['send.json', { delivered: true }]]) {
    const content = JSON.stringify(value);
    await writeFile(join(dir, path), content);
    artifacts.push({ path, bytes: Buffer.byteLength(content), sha256: createHash('sha256').update(content).digest('hex') });
  }
  const manifest = { schemaVersion: 1, id: 'run-1',
    scope: 'synthetic QA handoff', custodian: 'fixture', createdAt: runtime.finishedAt, retentionUntil: '2027-01-01',
    candidate: { commit: mergedSha, dirty: false, inputs: [{ path: 'test/cli_smoke.mjs',
      sha256: createHash('sha256').update(await readFile('test/cli_smoke.mjs')).digest('hex') }] },
    artifacts, plan: { artifact: 'plan.json', sha256: artifacts[0].sha256 },
    review: { decision: 'pending', reviewer: null, artifacts: [] },
    results: [{ id: 'send', level: 'business', summary: 'synthetic observation', artifacts: ['send.json'], status: 'passed' }] };
  await writeFile(join(dir, 'manifest.json'), JSON.stringify(manifest));
  assert.equal(mutationsCount, beforeMergingWrites);
  const inventory = await runCli(['--workflow', qaPath, 'qa', 'inventory']);
  assert.equal(inventory.body.data.items.find((item) => item.issue_ref === plan.issueRef).classification, 'from_merging');
  const inbox = await mkdtemp(join(dir, 'inbox-'));
  const bundle = await mkdtemp(join(inbox, 'bundle-'));
  const original = join(dir, 'runs', runtime.runId);
  await mkdir(original, { recursive: true });
  for (const file of ['manifest.json', 'plan.json', 'runtime.json', 'send.json']) {
    await cp(join(dir, file), join(original, file));
    await cp(join(dir, file), join(bundle, file));
  }
  const flags = ['--threads', '-', '--qa-inbox', inbox];
  const snapshot = JSON.stringify(mergeThreads);
  const wakePlan = async (threads = snapshot) => {
    const result = await runCli(['--workflow', qaPath, 'plan', ...flags], threads);
    assert.equal(result.code, 0);
    return result.body.data.actions.filter((a) => a.issue_ref === plan.issueRef);
  };
  assert.deepEqual(await wakePlan(), []);
  const rawDigest = createHash('sha256').update(await readFile(join(bundle, 'manifest.json'))).digest('hex');
  const projection = {
    issueRef: plan.issueRef, testEventId: plan.testEventId, instanceId: runtime.instanceId,
    runId: runtime.runId, mergedSha, archiveDirectory: original, manifestSha256: rawDigest,
    reviewDecision: 'pending', outcome: 'PASS', planSha256: artifacts[0].sha256,
  };
  const prepare = (changes = {}, project = PROJECT_ID) =>
    spawnSync(process.execPath, ['scripts/qa-ready.mjs', project, 'default', bundle], {
      input: JSON.stringify({ ...projection, ...changes }), encoding: 'utf8',
    });
  for (const bad of [{ outcome: 'FAIL' }, { reviewDecision: 'accepted' }, { testEventId: 'stale' },
    { planSha256: 'wrong' }, { manifestSha256: 'wrong' }, { archiveDirectory: bundle }]) {
    const rejected = prepare(bad);
    assert.equal(rejected.status, 1);
    assert.equal(rejected.stdout, '');
  }
  assert.equal(prepare({}, 'other').status, 1);
  const ready = prepare();
  assert.equal(ready.status, 0, ready.stderr);
  assert.equal(JSON.parse(ready.stdout).threadId, pilot.threadId);
  await writeFile(join(bundle, 'ready.json'), ready.stdout);
  const busy = JSON.stringify([{ ...pilot, status: 'running' }, mergeThreads[1]]);
  assert.deepEqual(await wakePlan(busy), []);
  const [wake] = await wakePlan();
  assert.equal(wake.action, 'qa_ready');
  assert.equal(wake.review_decision, 'pending');
  assert.equal(wake.archive, original);
  assert.deepEqual(wake.tool_calls, []);
  const claim = (threads) => runCli(['--workflow', qaPath, 'qa', 'claim', wake.claim_id, ...flags], threads);
  assert.equal((await claim(busy)).code, 3);
  const claims = await Promise.all([claim(snapshot), claim(snapshot)]);
  assert.deepEqual(claims.map((result) => result.code).sort(), [0, 3]);
  const calls = claims.find((result) => result.code === 0).body.data.tool_calls;
  assert.equal(calls.length, 1);
  assert.equal(calls[0].tool, 't3_thread_send');
  assert.equal(calls[0].arguments.threadId, pilot.threadId);
  assert.ok(calls[0].arguments.message.includes(original));
  assert.ok(!calls[0].arguments.message.includes(bundle));
  assert.equal(calls[0].arguments.clientRequestId, wake.client_request_id);
  assert.match(calls[0].arguments.message, /--from Test --to QA --from-event "test-1"/);
  assert.equal((await wakePlan())[0].reason, 'qa_outcome_pending');
  assert.equal(mutationsCount, beforeMergingWrites);
  assert.equal((await change('Test', 'QA', 'test-1', '--regression-archive', bundle)).code, 5);
  assert.equal(mutationsCount, beforeMergingWrites);

  const reviewed = await mkdtemp(join(dir, 'reviewed-'));
  for (const {path} of manifest.artifacts) await cp(join(bundle, path), join(reviewed, path));
  const review = JSON.stringify({ reviewer: pilot.threadId, decision: 'accepted', checked: ['send.json'] });
  await mkdir(join(reviewed, 'review'));
  const reviewPath = 'review/lead-review.json';
  await writeFile(join(reviewed, reviewPath), review);
  await writeFile(join(reviewed, 'manifest.json'), JSON.stringify({
    ...manifest, previous: { id: manifest.id, manifestSha256: rawDigest },
    artifacts: [...manifest.artifacts, { path: reviewPath, bytes: Buffer.byteLength(review),
      sha256: createHash('sha256').update(review).digest('hex') }],
    review: { decision: 'accepted', reviewer: pilot.threadId, artifacts: [reviewPath] },
  }));
  const reviewedManifest = await readFile(join(reviewed, 'manifest.json'));
  const mislabeled = JSON.parse(reviewedManifest);
  mislabeled.review.artifacts = ['send.json'];
  await writeFile(join(reviewed, 'manifest.json'), JSON.stringify(mislabeled));
  assert.equal((await change('Test', 'QA', 'test-1', '--regression-archive', reviewed)).code, 5);
  assert.equal(mutationsCount, beforeMergingWrites);
  await writeFile(join(reviewed, 'manifest.json'), reviewedManifest);
  assert.equal((await change('Test', 'QA', 'test-1', '--regression-archive', reviewed)).body.data.changed, true);
  assert.equal(createHash('sha256').update(await readFile(join(bundle, 'manifest.json'))).digest('hex'), rawDigest);
  recordEvent('Test', 'qa-1');
  assert.equal((await change('QA', 'Rework', 'qa-0')).code, 3);
  assert.equal((await change('QA', 'Rework', 'qa-1')).body.data.changed, true);
  assert.equal(mutationsCount, beforeMergingWrites + 2);
  recordEvent('QA', 'return-1');
  const qaActions = async () => {
    const plan = await runCli(['--workflow', qaPath, 'plan', '--threads', '-'], JSON.stringify(mergeThreads));
    assert.equal(plan.code, 0);
    return plan.body.data.actions.filter((action) => action.issue_ref === 'Acme/PowerAgent#248');
  };
  assert.equal((await qaActions())[0].thread_id, 'lead-248');
  qa.status = 'Done';
  recordEvent('QA', 'done-2');
  assert.equal((await qaActions())[0].reason, 'qa_closure_mismatch');
  qa.issueState = 'CLOSED';
  assert.equal((await qaActions())[0].action, 'release');
  assert.equal(mutationsCount, beforeMergingWrites + 2);

  // Switch to a witnessed Test failure with a new event on the same Project item.
  qa.issueState = 'OPEN';
  qa.status = 'Rework';
  qa.statusUpdatedAt = '2026-12-09T13:00:00Z';
  recordEvent('Test', 'return-2');
  qa.timelineEvents.push({id:'test-2', project:{id:PROJECT_ID}, createdAt:'2026-12-09T12:45:00Z',
    previousStatus:'Merging',status:'Test'});
  assert.equal((await qaActions())[0].rework_event_id, undefined);
  await writeFile(qaPath, qaWorkflow.replace('  states:', '  budget_shadow: true\n  states:'));
  const [resume] = await qaActions();
  assert.equal(resume.rework_event_id, 'return-2');
  assert.match(resume.tool_calls[0].arguments.message, /--from "Rework" --to "In Progress" --from-event "return-2"/);
  const claimReturn = id => change('Rework', 'In Progress', id);
  assert.equal((await claimReturn('return-1')).code, 3);
  assert.equal(mutationsCount, beforeMergingWrites + 2);
  const receipt = await claimReturn(resume.rework_event_id);
  assert.equal(receipt.code, 0);
  assert.equal(receipt.body.data.rework_created_at, '2026-12-09T13:00:00Z');
  assert.equal(receipt.body.data.claim_event_id, 'claim-2');
  assert.equal(receipt.body.data.test_started_at, '2026-12-09T12:45:00Z');
  const observed = await runCli(['--workflow', qaPath, 'issues', 'get', pilot.issue_ref]);
  const shadow = spawnSync(process.execPath, ['scripts/poweragent-budget.mjs', 'prepare'], {
    input: JSON.stringify({ claim: receipt.body.data, claimExitCode: receipt.code, claimEventId: 'claim-2',
      current: observed.body.data, readbackExitCode: observed.code, rounds: { total: null, phase: 0 } }), encoding: 'utf8',
  });
  assert.equal(shadow.status, 0);
  assert.deepEqual(JSON.parse(shadow.stdout), { mode: 'shadow', authorized: false, grantedRounds: 0,
    recommendation: 'HUMAN', reason: 'budget_uncertain_or_exhausted' });
  assert.equal((await claimReturn('return-2')).code, 3);
  assert.equal(mutationsCount, beforeMergingWrites + 3);
} finally {
  server.close();
  await rm(dir, { recursive: true, force: true });
}
