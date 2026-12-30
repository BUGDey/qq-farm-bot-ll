const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const fs = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');
const { createScheduler } = require('../dist/services/scheduler');

function harness(t) {
    t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 1_700_000_000_000 });
    const scheduler = createScheduler(`restaurant-timeout:${t.name}`);
    t.after(() => scheduler.clearAll());
    const filename = path.resolve(__dirname, '../dist/runtime/worker-manager.js');
    const realRequire = createRequire(filename);
    const sandbox = {
        require: name => name === '../services/scheduler'
            ? { createScheduler: () => scheduler } : realRequire(name),
        module: { exports: {} },
        exports: {},
        Buffer, process, console, setTimeout, clearTimeout,
    };
    vm.runInNewContext(fs.readFileSync(filename, 'utf8'), sandbox, { filename });

    const child = new EventEmitter();
    child.sent = [];
    child.send = message => child.sent.push(message);
    const workers = {};
    const manager = sandbox.module.exports.createWorkerManager({
        fork: () => child,
        runtimeMode: 'fork',
        processRef: { env: {}, execPath: process.execPath },
        mainEntryPath: 'fixture.js',
        workerScriptPath: 'fixture-worker.js',
        workers,
        globalLogs: [],
        log() {},
        addAccountLog() {},
        normalizeStatusForPanel: value => value || {},
        buildConfigSnapshotForAccount: () => ({}),
        getOfflineAutoDeleteMs: () => 3600000,
        triggerOfflineReminder() {},
        addOrUpdateAccount() {},
        deleteAccount() {},
    });
    manager.startWorker({ id: 'fixture', name: '餐厅测试', code: 'fixture-code', platform: 'qq' });

    function call(method, ...args) {
        const promise = manager.callWorkerApi('fixture', method, ...args);
        // 立即接收拒绝结果，虚拟时钟触发超时时也不会产生未处理的 Promise。
        const outcome = promise.then(result => ({ ok: true, result }), error => ({ ok: false, error }));
        const request = child.sent.at(-1);
        assert.equal(request.type, 'api_call');
        assert.equal(request.method, method);
        return { id: request.id, outcome };
    }

    return {
        call,
        child,
        scheduler,
        requests: workers.fixture.requests,
        reply(id, result, error) { child.emit('message', { type: 'api_response', id, result, error }); },
        async advance(ms) {
            t.mock.timers.tick(ms);
            await Promise.resolve();
        },
        assertCleared() {
            assert.equal(workers.fixture.requests.size, 0);
            assert.equal(scheduler.getSnapshot().taskCount, 0);
        },
    };
}

test('餐厅读取和操作超过默认十秒后仍接收结果并清理超时任务', async (t) => {
    for (const method of ['getRestaurantState', 'operateRestaurant', 'getRestaurantCareer', 'getRestaurantBag']) {
        await t.test(method, async (subtest) => {
            const h = harness(subtest);
            const request = h.call(method);
            await h.advance(10001);
            assert.equal(h.requests.has(request.id), true);
            const result = { method, status: 'confirmed' };
            h.reply(request.id, result);
            assert.deepEqual(await request.outcome, { ok: true, result });
            h.assertCleared();
            await h.advance(120000);
            h.assertCleared();
            assert.equal(h.child.sent.filter(message => message.type === 'api_call').length, 1);
        });
    }
});

test('餐厅自动化等待超过一百秒仍接收完成结果且不重复调用', async (t) => {
    const h = harness(t);
    const request = h.call('runRestaurantAutomation');
    await h.advance(100001);
    assert.equal(h.requests.has(request.id), true);
    const result = { completed: 6, failed: 0 };
    h.reply(request.id, result);
    assert.deepEqual(await request.outcome, { ok: true, result });
    h.assertCleared();
    await h.advance(120000);
    h.assertCleared();
    assert.equal(h.child.sent.filter(message => message.type === 'api_call').length, 1);
});

test('普通 API 保持十秒超时且不会中断同账号的餐厅请求', async (t) => {
    const h = harness(t);
    const ordinary = h.call('getSeeds');
    const restaurant = h.call('getRestaurantState', 'overview');
    await h.advance(9999);
    assert.equal(h.requests.size, 2);
    await h.advance(1);
    const failed = await ordinary.outcome;
    assert.equal(failed.ok, false);
    assert.equal(failed.error.message, 'API Timeout');
    assert.equal(h.requests.has(ordinary.id), false);
    assert.equal(h.requests.has(restaurant.id), true);
    assert.equal(h.scheduler.getSnapshot().taskCount, 1);
    h.reply(restaurant.id, { created: true });
    assert.equal((await restaurant.outcome).ok, true);
    h.assertCleared();
});

test('餐厅页面读取在前端预算前超时并隔离迟到回包', async (t) => {
    const h = harness(t);
    const first = h.call('getRestaurantState', 'overview');
    await h.advance(39999);
    assert.equal(h.requests.has(first.id), true);
    await h.advance(1);
    const failed = await first.outcome;
    assert.equal(failed.ok, false);
    assert.equal(failed.error.message, 'API Timeout');
    h.assertCleared();

    const second = h.call('getRestaurantState', 'overview');
    assert.notEqual(first.id, second.id);
    h.reply(first.id, { stale: true });
    assert.equal(h.requests.has(second.id), true);
    assert.equal(h.scheduler.getSnapshot().taskCount, 1);
    h.reply(second.id, { fresh: true });
    assert.deepEqual(await second.outcome, { ok: true, result: { fresh: true } });
    h.assertCleared();
});

test('餐厅自动化在一百一十秒结束等待并清理请求', async (t) => {
    const h = harness(t);
    const request = h.call('runRestaurantAutomation');
    await h.advance(109999);
    assert.equal(h.requests.has(request.id), true);
    await h.advance(1);
    const failed = await request.outcome;
    assert.equal(failed.ok, false);
    assert.equal(failed.error.message, 'API Timeout');
    h.assertCleared();
    h.reply(request.id, { completed: 6 });
    h.assertCleared();
});

test('餐厅 worker 业务失败保留错误信息并清理超时任务', async (t) => {
    const h = harness(t);
    const request = h.call('operateRestaurant', 'dispatchStudy', { gid: '123456', recipeId: 1901003 });
    await h.advance(15000);
    h.reply(request.id, undefined, { message: '不在对方餐厅内', code: 1054003 });
    const failed = await request.outcome;
    assert.equal(failed.ok, false);
    assert.equal(failed.error.message, '不在对方餐厅内');
    assert.equal(failed.error.code, 1054003);
    h.assertCleared();
    await h.advance(120000);
    h.assertCleared();
});
