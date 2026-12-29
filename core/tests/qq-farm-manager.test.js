const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const crypto = require('node:crypto');
const { spawnSync } = require('node:child_process');
const test = require('node:test');
const { configureNative, configureStore, resetAdmin } = require('../../tools/qq-farm-manager.cjs');

function fixture(t) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'qq-farm-manager-'));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    return dir;
}

test('扫码配置保留已有账号和其它登录选项；损坏配置不会被覆盖', (t) => {
    const file = path.join(fixture(t), 'store.json');
    fs.writeFileSync(file, '\uFEFF' + JSON.stringify({ accounts: [{ id: 'keep' }], loginSettings: { wechatQrLogin: false } }));
    configureStore(file, 'http://127.0.0.1:6099/plugin/qq-miniapp-openauth/api', 'fixture-token');
    const result = JSON.parse(fs.readFileSync(file));
    assert.deepEqual(result.accounts, [{ id: 'keep' }]);
    assert.equal(result.loginSettings.wechatQrLogin, false);
    assert.equal(result.loginSettings.qqQrLogin, true);
    // Docker 应清除外部接口，使用环境配置和共享 Token。
    configureStore(file, '', '');
    assert.equal(JSON.parse(fs.readFileSync(file)).loginSettings.napCatEndpoint, '');
    fs.writeFileSync(file, '{broken');
    assert.throws(() => configureStore(file, '', ''));
    assert.equal(fs.readFileSync(file, 'utf8'), '{broken');
});

test('原生 NapCat 安装复用内置插件，三个 Token 一致且重复配置不重复修改白名单', (t) => {
    const dir = fixture(t);
    const napcat = path.join(dir, 'napcat');
    const plugin = path.join(dir, 'bundled-plugin');
    const tokenFile = path.join(dir, 'auth', 'token');
    fs.mkdirSync(path.join(napcat, 'config'), { recursive: true });
    fs.mkdirSync(plugin);
    fs.writeFileSync(path.join(plugin, 'package.json'), '{"name":"qq-miniapp-openauth"}');
    fs.writeFileSync(path.join(plugin, 'index.mjs'), 'export const ready = true;');
    fs.writeFileSync(path.join(napcat, 'napcat.mjs'), 'const allowed = ["napcat-plugin-qce"];');
    fs.writeFileSync(path.join(napcat, 'config', 'webui.json'), '{"autoLoginAccount":"12345","other":true}');
    fs.writeFileSync(path.join(napcat, 'config', 'plugins.json'), '{"other-plugin":true}');
    configureNative(napcat, plugin, tokenFile, 'fixture-token-1');
    configureNative(napcat, plugin, tokenFile, 'fixture-token-1');
    const webui = JSON.parse(fs.readFileSync(path.join(napcat, 'config', 'webui.json')));
    const plugins = JSON.parse(fs.readFileSync(path.join(napcat, 'config', 'plugins.json')));
    const config = JSON.parse(fs.readFileSync(path.join(napcat, 'config', 'plugins', 'qq-miniapp-openauth', 'config.json')));
    assert.equal(webui.autoLoginAccount, '12345');
    assert.equal(webui.host, '127.0.0.1');
    assert.equal(webui.token, config.token);
    assert.equal(config.token, fs.readFileSync(tokenFile, 'utf8').trim());
    assert.equal(plugins['other-plugin'], true);
    assert.equal(plugins['qq-miniapp-openauth'], true);
    assert.equal(fs.readFileSync(path.join(napcat, 'napcat.mjs'), 'utf8').match(/"qq-miniapp-openauth"/g).length, 1);
    // 不兼容的 NapCat 版本需明确拒绝，不能写入半份配置。
    fs.writeFileSync(path.join(napcat, 'napcat.mjs'), 'const incompatible = [];');
    assert.throws(() => configureNative(napcat, plugin, tokenFile, 'different'), /whitelist/);
    assert.equal(fs.readFileSync(tokenFile, 'utf8').trim(), 'fixture-token-1');
});

test('密码重置兼容现有验证格式、保留账号并清除锁定，CLI 支持 Docker stdin', (t) => {
    const file = path.join(fixture(t), 'admin.json');
    fs.writeFileSync(file, '{"admin":{"username":"owner","createdAt":42}}');
    const secret = 'Fixture!42-test';
    assert.equal(resetAdmin(file, secret), 'owner');
    const result = JSON.parse(fs.readFileSync(file));
    assert.equal(result.admin.createdAt, 42);
    assert.equal(result.admin.mustChangePassword, true);
    const [salt, digest] = result.admin.password.split(':');
    assert.equal(crypto.pbkdf2Sync(secret, salt, 100000, 64, 'sha512').toString('hex'), digest);
    assert.ok(fs.existsSync(file + '.bak'));
    assert.deepEqual(JSON.parse(fs.readFileSync(path.join(path.dirname(file), 'login-attempts.json'))), {});
    const store = path.join(path.dirname(file), 'store.json');
    const helper = fs.readFileSync(path.join(__dirname, '../../tools/qq-farm-manager.cjs'), 'utf8');
    const cli = spawnSync(process.execPath, ['-', 'configure-store', store, '', ''], { input: helper, encoding: 'utf8' });
    assert.equal(cli.status, 0, cli.stderr);
    assert.equal(JSON.parse(fs.readFileSync(store)).loginSettings.qqQrLogin, true);
});

const bash = process.env.BASH_BIN || (process.platform === 'win32' ? 'C:/Program Files/Git/bin/bash.exe' : 'bash');
function runShell(script) {
    return spawnSync(bash, ['-s'], { cwd: path.join(__dirname, '../..'), input: 'source ./qq-farm.sh\n' + script, encoding: 'utf8' });
}

test('只停后端保留会话宿主，整套停止才停止所有服务，Compose 命令按服务限定', () => {
    const script = [
        'source_control(){ printf "control:%s\n" "$*"; }',
        'compose_cmd(){ printf "compose:%s\n" "$*"; }',
        'stop_napcat(){ printf "napcat:stop\n"; }',
        'report_panel_access(){ :; }',
        'stop_farm source',
        'stop_stack source',
        'stop_farm docker',
        'stop_stack docker',
        'start_docker',
    ].join('\n');
    const result = runShell(script + '\n');
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /control:stop backend/);
    assert.match(result.stdout, /control:stop all/);
    assert.match(result.stdout, /compose:stop qq-farm-bot\n/);
    assert.match(result.stdout, /compose:--profile napcat stop qq-farm-bot session-host napcat/);
    assert.match(result.stdout, /compose:up -d --build qq-farm-bot session-host/);
});

test('默认帮助和 source 不安装依赖；原生安装流程无需外部授权服务', () => {
    const result = runShell([
        'preflight_install(){ printf "preflight\n"; }',
        'read_settings(){ :; }',
        'install_napcat_shell(){ printf "install-native\n"; }',
        'configure_napcat(){ printf "configure-plugin\n"; }',
        'configure_source(){ printf "configure-source\n"; }',
        'restart_napcat(){ printf "start-napcat\n"; }',
        'start_source(){ printf "start-host-and-backend\n"; }',
        'auto_install_shell',
    ].join('\n') + '\n');
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(result.stdout.trim().split(/\r?\n/), ['preflight', 'install-native', 'configure-plugin', 'configure-source', 'start-napcat', 'start-host-and-backend']);
    const help = spawnSync(bash, ['qq-farm.sh', '--help'], { cwd: path.join(__dirname, '../..'), encoding: 'utf8' });
    assert.equal(help.status, 0, help.stderr);
    assert.match(help.stdout, /BUGDey\/qq-farm-bot-ll/);
});

test('Docker 自动配置流程使用内置服务，不需要宿主 Node 或外部授权服务', () => {
    const result = runShell([
        'preflight_install(){ printf "preflight:%s\n" "$*"; }',
        'set_compose_env(){ printf "env:%s\n" "$*"; }',
        'install_napcat_docker(){ printf "napcat:install\n"; }',
        'start_docker(){ printf "farm:start\n"; }',
        'configure_docker(){ printf "farm:configure\n"; }',
        'auto_install_docker',
    ].join('\n') + '\n');
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(result.stdout.trim().split(/\r?\n/), [
        'preflight:docker', 'env:NAPCAT_LOGIN_ENABLED true', 'napcat:install', 'farm:start', 'farm:configure',
    ]);
});

test('Docker 镜像下载回退使用 Compose 配置中的镜像版本', () => {
    const result = runShell([
        'need(){ :; }',
        'mkdir(){ :; }',
        'compose_cmd(){ if [[ "$1" == config ]]; then echo NAPCAT_IMAGE=example/napcat:custom; fi; }',
        'ensure_napcat_image(){ echo "image:$NAPCAT_IMAGE"; }',
        'save_state(){ :; }',
        'install_napcat_docker',
        'echo "mode:$NAPCAT_MODE"',
    ].join('\n') + '\n');
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(result.stdout.trim().split(/\r?\n/), ['image:example/napcat:custom', 'mode:docker']);
});
