const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

function makeGit(remoteUrl, branch = 'main') {
    const calls = [];
    const execGit = async (_cwd, args) => {
        calls.push(args);
        const command = args.join(' ');
        if (args[0] === '--version') return 'git version 2.0';
        if (command.includes('rev-parse --abbrev-ref HEAD')) return 'main\n';
        if (command.includes('rev-parse HEAD')) return 'abc123\n';
        if (command.includes('rev-parse --short HEAD')) return 'abc123\n';
        if (command.includes('log -1')) return '当前版本\n';
        if (command.includes('rev-parse --abbrev-ref --symbolic-full-name')) return 'origin/' + branch + '\n';
        if (command.includes('config --get branch.main.remote')) return 'origin\n';
        if (command.includes('remote get-url origin')) return remoteUrl + '\n';
        if (command.includes('status --porcelain')) return '';
        if (command.includes('rev-list --left-right')) return '0 0\n';
        return '';
    };
    return { execGit, calls };
}

function makeService(remoteUrl, branch = 'main') {
    const { createSystemUpdateService } = require('../dist/services/system-update');
    const git = makeGit(remoteUrl, branch);
    const runtimeDir = fs.mkdtempSync(path.join(os.tmpdir(), 'system-update-'));
    const service = createSystemUpdateService({
        repoRoot: process.cwd(),
        runtimeDir,
        isDocker: false,
        execGit: git.execGit,
    });
    return { service, calls: git.calls, runtimeDir };
}

test('版本更新只允许指定仓库的 main 分支', async (t) => {
    const accepted = makeService('https://github.com/BUGDey/qq-farm-bot-ll.git');
    t.after(() => fs.rmSync(accepted.runtimeDir, { recursive: true, force: true }));
    const status = await accepted.service.getStatus(true);
    assert.equal(status.canCheck, true);
    assert.equal(status.remoteBranch, 'main');

    const wrongRemote = makeService('https://example.invalid/other/repo.git');
    t.after(() => fs.rmSync(wrongRemote.runtimeDir, { recursive: true, force: true }));
    assert.equal((await wrongRemote.service.getStatus(true)).canCheck, false);
    await assert.rejects(() => wrongRemote.service.checkForUpdates(), /指定的更新仓库/);
    assert.equal(wrongRemote.calls.some((args) => args.includes('fetch')), false);
});

test('版本更新允许镜像包裹的指定仓库，拒绝其它分支', async (t) => {
    const proxied = makeService('https://mirror.example/https://github.com/BUGDey/qq-farm-bot-ll.git');
    t.after(() => fs.rmSync(proxied.runtimeDir, { recursive: true, force: true }));
    assert.equal((await proxied.service.getStatus(true)).canCheck, true);

    const wrongBranch = makeService('https://github.com/BUGDey/qq-farm-bot-ll.git', 'master');
    t.after(() => fs.rmSync(wrongBranch.runtimeDir, { recursive: true, force: true }));
    assert.equal((await wrongBranch.service.getStatus(true)).canCheck, false);
    await assert.rejects(() => wrongBranch.service.checkForUpdates(), /main 分支/);
});
