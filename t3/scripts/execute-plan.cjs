'use strict';

const launch = 't3_thread_launch';
const link = 'link_issue';
const rename = 't3_thread_update';
const ungroup = 't3_thread_group';
const organize = 't3_thread_organize';
const read = 't3_thread_read';
const send = 't3_thread_send';
const launchedId = '$launched.threadId';
const runStatuses = ['preparing', 'queued', 'starting', 'running', 'waiting', 'completed'];

const record = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);
const present = (value) => typeof value === 'string' && value.trim().length > 0;
const id = (value) => typeof value === 'string' && /^[A-Za-z0-9._:%+@~=/\-]{1,512}$/.test(value);
const issueRef = (value) => typeof value === 'string' && /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+#[1-9][0-9]*$/.test(value);
const httpsUrl = (value) => typeof value === 'string' && /^https:\/\/[^\s<>]+$/u.test(value);
const empty = (value) => value == null || (Array.isArray(value) && value.length === 0);
const clear = (value) => value == null || value === false;

function matches(value, required, optional = {}) {
  return record(value) &&
    Object.entries(required).every(([key, check]) => Object.hasOwn(value, key) && check(value[key])) &&
    Object.keys(value).every((key) =>
      Object.hasOwn(required, key) || (Object.hasOwn(optional, key) && optional[key](value[key])));
}

function steps(action) {
  if (!record(action) || !issueRef(action.issue_ref) || !Array.isArray(action.tool_calls)) return null;
  const same = (expected) => (value) => value === expected;
  const isDispatch = action.action === 'dispatch';
  const target = isDispatch ? launchedId : action.thread_id;
  const address = { threadId: same(target) };
  const optionalTarget = { environmentId: id };
  if (!isDispatch && !id(target)) return null;
  const linkStep = [link, { ...address, url: (url) => httpsUrl(url) && url === action.url }, { projectId: id }];
  const renameStep = [rename, {
    ...address,
    action: same('rename'),
    title: (title) => present(title) && title === action.title,
    clientRequestId: same(isDispatch ? 'rename:' + action.client_request_id : 'rename:repair:' + target),
  }, optionalTarget];

  switch (action.action) {
    case 'dispatch': {
      const args = action.tool_calls[0]?.arguments;
      if (!record(args) || !present(action.client_request_id)) return null;
      const start = [launch, {
        title: (value) => present(value) && value === (action.launch_title || action.title),
        message: present,
        clientRequestId: same(action.client_request_id),
        workspaceStrategy: (value) => matches(value, {
          type: same('worktree'), startFromOrigin: same(true),
        }, { baseRef: present }),
      }, {
        projectId: id,
        environmentId: id,
        modelSelection: (value) => matches(value, { model: present }, {
          provider: present, instanceId: present, options: record,
        }),
      }];
      const calls = [
        start,
        ...(!Object.hasOwn(args, 'environmentId') ? [linkStep] : []),
        renameStep,
        [ungroup, { ...address, action: same('ungroup') }, optionalTarget],
        [organize, { ...address, action: same('unpin') }, optionalTarget],
      ];
      return calls;
    }
    case 'repair': {
      if (typeof action.link !== 'boolean') return null;
      const remote = Object.hasOwn(action.tool_calls.at(-1)?.arguments ?? {}, 'environmentId');
      return action.link && !remote ? [linkStep, renameStep] : [renameStep];
    }
    case 'release':
      return [[organize, { ...address, action: same('archive') }, optionalTarget]];
    case 'resume':
    case 'qa_ready': {
      if (!present(action.client_request_id)) return null;
      const qa = action.action === 'qa_ready';
      if (qa && !(action.worker === 'ming' && id(action.projectId) && id(action.latestRunId))) return null;
      return [[send, {
        ...address,
        mode: same('queue'),
        clientRequestId: same(action.client_request_id),
        message: (value) => present(value) &&
          (!qa || value.startsWith('SYMPHONY_T3_QA_V1 ' + action.client_request_id + '\n')),
      }, qa ? {} : optionalTarget]];
    }
    default:
      return null;
  }
}

function validCalls(action) {
  const expected = steps(action);
  if (!expected || expected.length !== action.tool_calls.length) return false;
  const launchArgs = action.action === 'dispatch' ? action.tool_calls[0].arguments : null;
  return expected.every(([tool, required, optional], index) => {
    const entry = action.tool_calls[index];
    if (!matches(entry, { tool: (value) => value === tool, arguments: (value) => matches(value, required, optional) })) {
      return false;
    }
    if (!launchArgs || index === 0) return true;
    return tool === link
      ? entry.arguments.projectId === launchArgs.projectId
      : entry.arguments.environmentId === launchArgs.environmentId;
  });
}

function responseData(envelope) {
  if (!record(envelope) || (envelope.isError !== undefined && envelope.isError !== false)) return null;
  let data = envelope.structuredContent;
  if (data === undefined && envelope.content?.length === 1 && envelope.content[0]?.type === 'text') {
    try {
      data = JSON.parse(envelope.content[0].text);
    } catch {
      return null;
    }
  }
  if (!record(data) || Object.hasOwn(data, 'error') || data.ok === false || data.success === false) return null;
  return data;
}

function stillIdle(thread, action) {
  return record(thread) &&
    thread.threadId === action.thread_id && thread.projectId === action.projectId &&
    thread.latestRunId === action.latestRunId && (thread.status === 'idle' || thread.status === 'completed') &&
    thread.activeRunId === null && thread.pendingRequestCount === 0 &&
    Array.isArray(thread.pendingBackgroundTasks) && thread.pendingBackgroundTasks.length === 0 && empty(thread.pendingQuestionRequestIds) &&
    clear(thread.waitingForInput) && thread.blockedOnThreadWait === false &&
    thread.archived === false && thread.snoozed === false;
}

function confirmed(tool, args, result) {
  switch (tool) {
    case launch:
      return id(result.threadId) && id(result.runId) && id(result.projectId) &&
        (args.projectId === undefined || args.projectId === result.projectId) &&
        runStatuses.includes(result.status);
    case link:
      return result.url === args.url && typeof result.alreadyLinked === 'boolean';
    case rename:
      return result.threadId === args.threadId && result.action === args.action &&
        result.title === args.title && Number.isSafeInteger(result.sequence);
    case ungroup:
    case organize:
      return Number.isSafeInteger(result.sequence);
    case send:
      return result.threadId === args.threadId && id(result.runId) && id(result.messageId) &&
        (result.delivery === 'started' || result.delivery === 'queued') && runStatuses.includes(result.status);
  }
}

function isThreadLink(value) {
  if (typeof value !== 'string' || value.length > 2048 || /[\u0000-\u001f\u007f]/u.test(value)) return false;
  const target = /^(?:\[.*\]\(<([^<>]+)>\)|\[.*\]\(([^()<>]+)\)|<([^<>]+)>|([^\s<>]+))$/u.exec(value);
  if (!target) return false;
  const url = target.slice(1).find(Boolean);
  return /^(?:t3-thread:\/\/|https:\/\/)[^\s<>]+$/u.test(url);
}

function receipt(step, result, args) {
  const value = { ...step };
  const threadId = result.threadId ?? args.threadId;
  if (id(threadId)) value.threadId = threadId;
  if (id(result.runId)) value.runId = result.runId;
  if (Number.isSafeInteger(result.sequence)) value.sequence = result.sequence;
  if (isThreadLink(result.link)) value.link = result.link;
  return value;
}

module.exports = async function executePlan(batch, call) {
  const completed = [];
  let failedStep = { tool: 'validate' };
  let partialLaunch;
  const fail = (reason) => Object.assign(new Error(reason), { failedStep, completed, partialLaunch });

  if (!record(batch) || !Number.isFinite(batch.expires) || !Array.isArray(batch.actions) || !batch.actions.length) {
    throw fail('Invalid claimed plan');
  }
  const { actions, expires } = batch;
  if (actions.length !== 1 && actions.some((action) => action?.action === 'qa_ready')) {
    throw fail('QA must be the only action');
  }
  for (const [actionIndex, action] of actions.entries()) {
    if (!validCalls(action)) {
      failedStep = { tool: 'validate', actionIndex };
      throw fail('Invalid action or tool arguments');
    }
  }

  const invoke = async (tool, args, step) => {
    failedStep = { ...step, tool };
    if (Date.now() / 1000 >= expires) throw fail('Claimed plan expired');
    let envelope;
    try {
      envelope = await call(tool, args);
    } catch {
      throw fail('Tool call failed');
    }
    const result = responseData(envelope);
    if (!result) throw fail('Tool returned an error or incomplete response');
    return result;
  };

  for (const [actionIndex, action] of actions.entries()) {
    let threadId;
    partialLaunch = undefined;
    const context = { actionIndex, action: action.action, issueRef: action.issue_ref };
    if (action.action === 'qa_ready') {
      const result = await invoke(read, { threadId: action.thread_id, limit: 1 }, context);
      if (!stillIdle(result.thread, action)) throw fail('QA target changed or its idle state is unconfirmed');
    }
    for (const [callIndex, entry] of action.tool_calls.entries()) {
      const { tool } = entry;
      const args = JSON.parse(JSON.stringify(entry.arguments));
      if (args.threadId === launchedId) args.threadId = threadId;
      const step = { ...context, callIndex };
      const result = await invoke(tool, args, step);
      const current = receipt(failedStep, result, args);
      if (tool === launch && id(result.threadId)) partialLaunch = current;
      if (!confirmed(tool, args, result)) throw fail('Tool response did not confirm the requested action');
      if (tool === launch) threadId = result.threadId;
      completed.push(current);
    }
  }
  return { completed };
};
