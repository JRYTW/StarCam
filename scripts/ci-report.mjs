// node scripts/ci-report.mjs NAME PATH... , on GitHub Actions only: puts small result files of this run on the branch
// ci/NAME (one commit, replaced every time), so that `git fetch` is enough to read them. Needs contents: write.
import { execFileSync } from 'node:child_process';
import { cpSync, mkdirSync, mkdtempSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const MAX_FILE = 3_000_000;
const MAX_TOTAL = 60_000_000;
const { GITHUB_ACTIONS, GITHUB_REPOSITORY, GITHUB_TOKEN, GITHUB_SHA, GITHUB_RUN_ID, GITHUB_RUN_NUMBER, JOB_STATUS } = process.env;
const [name, ...sources] = process.argv.slice(2);
if (!GITHUB_ACTIONS || !GITHUB_TOKEN || !/^[a-z0-9-]+$/.test(name ?? '')) throw new Error('only for GitHub Actions');

const dir = mkdtempSync(path.join(os.tmpdir(), 'ci-report-'));
let total = 0;
const skipped = [];
for (const s of sources) {
  try {
    cpSync(s, path.join(dir, path.basename(s)), {
      recursive: true,
      filter: (from) => {
        const st = statSync(from);
        if (st.isDirectory()) return true;
        if (st.size > MAX_FILE || total + st.size > MAX_TOTAL) return skipped.push(`${from} (${st.size} bytes)`), false;
        total += st.size;
        return true;
      },
    });
  } catch (e) {
    skipped.push(`${s}: ${e.message}`);
  }
}
writeFileSync(path.join(dir, 'RUN.txt'), [`${name} run ${GITHUB_RUN_NUMBER} (${GITHUB_RUN_ID})`, `commit ${GITHUB_SHA}`, `status ${JOB_STATUS ?? '?'}`, ...skipped.map((s) => `left out: ${s}`), ''].join('\n'));
mkdirSync(dir, { recursive: true });
const git = (...a) => execFileSync('git', a, { cwd: dir, stdio: 'inherit' });
git('init', '-q');
git('add', '-A', '-f');
git('-c', 'user.name=github-actions', '-c', 'user.email=github-actions@users.noreply.github.com', 'commit', '-qm', `${name} run ${GITHUB_RUN_NUMBER}`);
const auth = Buffer.from(`x-access-token:${GITHUB_TOKEN}`).toString('base64');
git('-c', `http.extraheader=AUTHORIZATION: basic ${auth}`, 'push', '-qf', `https://github.com/${GITHUB_REPOSITORY}.git`, `HEAD:refs/heads/ci/${name}`);
console.log(`ci/${name}: ${readdirSync(dir).join(', ')}`);
rmSync(dir, { recursive: true, force: true });
