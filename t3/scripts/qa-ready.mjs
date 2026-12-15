// Read one KOMP projection on stdin. Emit only the controller marker.
// The publisher supplies its trusted Project and worker, and a private copy
// of the sealed archive. Never write into the original or send a message.
import { createHash } from 'node:crypto';
import { lstatSync, readFileSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';

const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const id = value => typeof value === 'string' && /^[A-Za-z0-9_:.%=-]+$/.test(value);

function readCopy(root, file, digest) {
  const path = join(root, file);
  const stat = lstatSync(path);
  if (!stat.isFile() || stat.nlink !== 1) throw Error();
  const bytes = readFileSync(path);
  if (sha256(bytes) !== digest) throw Error();
  return JSON.parse(bytes);
}

function marker(projectId, worker, copy) {
  const p = JSON.parse(readFileSync(0, 'utf8'));
  const path = p.archiveDirectory;
  if (!id(projectId) || !id(worker) || !lstatSync(copy).isDirectory() ||
      !id(p.runId) || p.reviewDecision !== 'pending' || p.outcome !== 'PASS' ||
      !/^\/[A-Za-z0-9_./+-]+$/.test(path) || resolve(path) !== path ||
      basename(path) !== p.runId || basename(dirname(path)) !== 'runs' ||
      resolve(copy) === path) throw Error();

  const plan = readCopy(copy, 'plan.json', p.planSha256);
  const manifest = readCopy(copy, 'manifest.json', p.manifestSha256);
  if (!id(plan.leadThreadId) || !id(plan.projectItemId) || (plan.projectId != null && plan.projectId !== projectId) ||
      manifest.id !== p.runId || manifest.review.decision !== 'pending' ||
      manifest.plan.artifact !== 'plan.json' || manifest.plan.sha256 !== p.planSha256 ||
      !['issueRef', 'testEventId', 'mergedSha', 'instanceId'].every(k => typeof p[k] === 'string' && p[k] === plan[k])) {
    throw Error();
  }

  return {
    schemaVersion: 1, projectId, worker, threadId: plan.leadThreadId,
    issueRef: p.issueRef, testEventId: p.testEventId, mergedSha: p.mergedSha, instanceId: p.instanceId,
    runId: p.runId, planSha256: p.planSha256, manifestSha256: p.manifestSha256,
    outcome: p.outcome, reviewDecision: p.reviewDecision, archiveDirectory: path,
  };
}

try {
  if (process.argv.length !== 5) throw Error();
  console.log(JSON.stringify(marker(...process.argv.slice(2))));
} catch {
  console.error('Invalid KOMP projection, Project, worker or archive copy. No marker generated.');
  process.exitCode = 1;
}
