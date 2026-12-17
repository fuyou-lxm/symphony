'use strict';

const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const test = require('node:test');
const vm = require('node:vm');
const executePlan = require('../scripts/execute-plan.cjs');

const now = () => Date.now() / 1000;
const batch = (...actions) => ({ actions, expires: now() + 60 });
const call = (tool, args) => ({ tool, arguments: args });
const envelope = (structuredContent) => ({ structuredContent, content: [] });

function dispatch(number, environmentId) {
  const issue_ref = 'owner/repo#' + number;
  const title = '#' + number + ' · 主题';
  const launch_title = '[' + issue_ref + ']';
  const url = 'https://github.com/owner/repo/issues/' + number;
  const client_request_id = 'dispatch:' + issue_ref;
  const projectId = 'project';
  const env = environmentId ? { environmentId } : {};
  const target = { threadId: '$launched.threadId', ...env };
  return {
    action: 'dispatch', issue_ref, title, launch_title, url, client_request_id,
    tool_calls: [
      call('t3_thread_launch', {
        title: launch_title,
        clientRequestId: client_request_id,
        message: ('原始文本 💡 `backticks` $launched.threadId \r\n').repeat(2000) + number,
        workspaceStrategy: { type: 'worktree', startFromOrigin: true, baseRef: 'origin/main' },
        modelSelection: { model: 'lead-model', instanceId: 'instance', options: { effort: 'high' } },
        ...env, projectId,
      }),
      ...(!environmentId ? [call('link_issue', { ...target, url, projectId })] : []),
      call('t3_thread_update', { ...target, action: 'rename', title, clientRequestId: 'rename:' + client_request_id }),
      call('t3_thread_group', { ...target, action: 'ungroup' }),
      call('t3_thread_organize', { ...target, action: 'unpin' }),
    ],
  };
}

const threadLink = (threadId) => '[任务 (待办)](t3-thread://v1/environment/' + threadId + ')';

function respond(tool, args) {
  switch (tool) {
    case 't3_thread_launch': {
      const threadId = 'thread-' + args.title.match(/\d+/)[0];
      return envelope({ threadId, projectId: args.projectId, runId: 'run%3A+' + threadId, status: 'queued',
        link: threadLink(threadId), secret: 'must not reach receipts' });
    }
    case 'link_issue':
      return envelope({ url: args.url, projectId: 'mcp:tracker-project', alreadyLinked: false });
    case 't3_thread_update':
      return envelope({ threadId: args.threadId, title: args.title, action: args.action, sequence: 2 });
    case 't3_thread_send':
      return envelope({ threadId: args.threadId, messageId: 'message-1', runId: 'run-qa',
        status: 'starting', delivery: 'started', link: threadLink(args.threadId) });
    default:
      return envelope({ sequence: 3 });
  }
}

test('runs two large dispatches in an isolate without Node or a structured clone', async () => {
  const source = readFileSync(require.resolve('../scripts/execute-plan.cjs'), 'utf8');
  const context = vm.createContext({ module: { exports: {} } });
  vm.runInContext(source, context);
  const planned = batch(dispatch(11), dispatch(22, 'remote/worker'));
  const original = JSON.stringify(planned);
  const actual = [];
  const result = await context.module.exports(planned, async (tool, args) => {
    actual.push({ tool, arguments: JSON.parse(JSON.stringify(args)) });
    return respond(tool, args);
  });

  const expected = planned.actions.flatMap(({ tool_calls }, index) =>
    tool_calls.map(({ tool, arguments: args }) => call(tool, {
      ...args,
      ...(args.threadId ? { threadId: index === 0 ? 'thread-11' : 'thread-22' } : {}),
    })));
  assert.deepEqual(actual, expected);
  assert.equal(JSON.stringify(planned), original);
  assert.equal(result.completed.length, 9);
  assert.equal(result.completed[0].link, threadLink('thread-11'));
  assert.equal(result.completed[5].link, threadLink('thread-22'));
  assert.doesNotMatch(JSON.stringify(result), /lead-model|must not reach receipts|原始文本/u);
});

test('rejects a malformed later action before the first write', async () => {
  const invalid = [
    { ...dispatch(2), tool_calls: [] },
    { ...dispatch(2), tool_calls: [call('delegate_task', {})] },
    dispatch(2),
    dispatch(2, 'remote-worker'),
  ];
  invalid[2].tool_calls[1].arguments.threadId = '$launched.runId';
  delete invalid[3].tool_calls[1].arguments.environmentId;
  for (const action of invalid) {
    let called = false;
    await assert.rejects(executePlan(batch(dispatch(1), action), async () => {
      called = true;
    }), { failedStep: { tool: 'validate', actionIndex: 1 } });
    assert.equal(called, false);
  }
});

function qa() {
  const client_request_id = 'qa:claim';
  return {
    action: 'qa_ready', issue_ref: 'owner/repo#13', worker: 'ming', projectId: 'project',
    thread_id: 'thread-13', latestRunId: 'run-previous', client_request_id,
    tool_calls: [call('t3_thread_send', {
      threadId: 'thread-13', clientRequestId: client_request_id,
      mode: 'queue', message: 'SYMPHONY_T3_QA_V1 ' + client_request_id + '\n正文',
    })],
  };
}

const idleThread = {
  threadId: 'thread-13', projectId: 'project', latestRunId: 'run-previous', status: 'completed',
  activeRunId: null, pendingRequestCount: 0, pendingBackgroundTasks: [], pendingQuestionRequestIds: [],
  waitingForInput: false, blockedOnThreadWait: false, archived: false, snoozed: false,
};

test('QA reads the local target immediately before its verbatim queued send', async () => {
  const action = qa();
  const actual = [];
  const result = await executePlan(batch(action), async (tool, args) => {
    actual.push(call(tool, args));
    return tool === 't3_thread_read' ? envelope({ thread: idleThread }) : respond(tool, args);
  });
  assert.deepEqual(actual, [call('t3_thread_read', { threadId: 'thread-13', limit: 1 }), ...action.tool_calls]);
  assert.equal(result.completed[0].link, threadLink('thread-13'));
});

test('QA stops on a changed or incomplete thread read before sending', async () => {
  const changes = [
    { threadId: 'wrong' }, { projectId: 'wrong' }, { latestRunId: 'new' }, { status: 'interrupted' },
    { activeRunId: 'new' }, { pendingRequestCount: 1 }, { pendingRequestCount: undefined },
    { pendingBackgroundTasks: [{}] }, { pendingQuestionRequestIds: ['question'] }, { waitingForInput: true },
    { pendingBackgroundTasks: undefined }, { blockedOnThreadWait: undefined },
    { blockedOnThreadWait: true }, { archived: true }, { snoozed: true },
  ];
  for (const change of changes) {
    const actual = [];
    await assert.rejects(executePlan(batch(qa()), async (tool) => {
      actual.push(tool);
      return envelope({ thread: { ...idleThread, ...change } });
    }), { failedStep: { actionIndex: 0, action: 'qa_ready', issueRef: 'owner/repo#13', tool: 't3_thread_read' } });
    assert.deepEqual(actual, ['t3_thread_read']);
  }
});

test('stops after the first tool error and returns compact partial launch information', async () => {
  const actual = [];
  await assert.rejects(executePlan(batch(dispatch(1), dispatch(2)), async (tool, args) => {
    actual.push(tool);
    if (tool === 'link_issue') throw new Error('private response');
    return respond(tool, args);
  }), (error) => {
    assert.equal(error.failedStep.tool, 'link_issue');
    assert.equal(error.completed.length, 1);
    assert.equal(error.partialLaunch.link, threadLink('thread-1'));
    assert.doesNotMatch(JSON.stringify(error) + error.message, /private response/u);
    return true;
  });
  assert.deepEqual(actual, ['t3_thread_launch', 'link_issue']);
});

test('fails closed after an incomplete launch response and keeps its known thread', async () => {
  const actual = [];
  await assert.rejects(executePlan(batch(dispatch(1)), async (tool) => {
    actual.push(tool);
    return envelope({ threadId: 'thread-1', link: threadLink('thread-1') });
  }), (error) => {
    assert.equal(error.failedStep.tool, 't3_thread_launch');
    assert.equal(error.completed.length, 0);
    assert.equal(error.partialLaunch.threadId, 'thread-1');
    return true;
  });
  assert.deepEqual(actual, ['t3_thread_launch']);
});

test('checks expiry before each call, including between the QA read and send', async (t) => {
  t.mock.method(Date, 'now', () => 100000);
  let count = 0;
  const expired = { expires: 100, actions: [dispatch(1)] };
  await assert.rejects(executePlan(expired, async () => count++), /expired/u);
  assert.equal(count, 0);

  const short = { expires: 101, actions: [qa()] };
  const calls = [];
  await assert.rejects(executePlan(short, async (tool) => {
    calls.push(tool);
    t.mock.method(Date, 'now', () => 101000);
    return envelope({ thread: idleThread });
  }), (error) => error.failedStep.tool === 't3_thread_send' && /expired/u.test(error.message));
  assert.deepEqual(calls, ['t3_thread_read']);
});

test('accepts linked repair, rename-only repair, archive, and queue calls', async () => {
  const threadId = 'thread-1';
  const projectId = 'project';
  const url = 'https://github.com/owner/repo/issues/1';
  const title = '#1 · repaired';
  const clientRequestId = 'rename:repair:' + threadId;
  const repair = {
    action: 'repair', issue_ref: 'owner/repo#1', thread_id: threadId, url, title, link: true,
    tool_calls: [
      call('link_issue', { threadId, url, projectId }),
      call('t3_thread_update', { threadId, title, action: 'rename', clientRequestId }),
    ],
  };
  const remoteTarget = { threadId: 'thread-2', environmentId: 'remote-worker' };
  const remoteRepair = {
    ...repair, issue_ref: 'owner/repo#2', thread_id: remoteTarget.threadId, link: false,
    tool_calls: [call('t3_thread_update', {
      ...remoteTarget, title, action: 'rename', clientRequestId: 'rename:repair:' + remoteTarget.threadId,
    })],
  };
  const resume = {
    action: 'resume', issue_ref: 'owner/repo#2', thread_id: remoteTarget.threadId, client_request_id: 'resume:2',
    tool_calls: [call('t3_thread_send', {
      ...remoteTarget, mode: 'queue', message: '待办', clientRequestId: 'resume:2',
    })],
  };
  const release = {
    action: 'release', issue_ref: 'owner/repo#1', thread_id: threadId,
    tool_calls: [call('t3_thread_organize', { threadId, action: 'archive' })],
  };

  const actual = [];
  const actions = [repair, remoteRepair, release, resume];
  const result = await executePlan(batch(...actions), async (tool, args) => {
    actual.push(call(tool, args));
    return respond(tool, args);
  });
  assert.deepEqual(actual, actions.flatMap((action) => action.tool_calls));
  assert.equal(result.completed.length, 5);
});

test('uses a JSON text response when the MCP envelope has no structured content', async () => {
  const result = await executePlan(batch(dispatch(1)), (tool, args) => ({
    content: [{ type: 'text', text: JSON.stringify(respond(tool, args).structuredContent) }],
  }));
  assert.equal(result.completed[0].threadId, 'thread-1');
  assert.equal(result.completed[0].link, threadLink('thread-1'));
});
