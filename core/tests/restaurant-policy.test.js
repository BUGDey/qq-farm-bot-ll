const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { makeGuard } = require('../dist/services/restaurant/auto-budget');
const { getAmbientSendContext } = require('../dist/services/ranch/context');
const { normalizeOption } = require('../dist/config/restaurant-policy');

function fixture(t) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'restaurant-budget-'));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const config = { restaurant_coin_reserve: 5, restaurant_daily_coin_limit: 12 };
    const items = [{ itemId: 1034, count: 20 }, { itemId: 1004, count: 80 }, { itemId: 1036, count: 40 }];
    const init = (day = '2026-12-29') => makeGuard(config, { bag: { bagType: 3, allItems: items } },
        { file: path.join(dir, 'account.json'), day });
    const quote = { key: 'stock:1', label: '补货', amount: 10, currency: 1034 };
    const ok = async () => ({ completed: 1, costs: [{ itemId: 1034, amount: 10 }] });
    return { config, items, init, quote, ok };
}

function legacyFixture(t) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'restaurant-legacy-budget-'));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const scope = {
        file: path.join(dir, 'restaurant-auto-1.json'),
        legacyAccount: path.join(dir, 'restaurant-auto', '1.json'),
        legacy: path.join(dir, 'restaurant-auto'),
        day: '2026-12-29',
    };
    const snapshot = { bag: { bagType: 3, allItems: [{ itemId: 1034, count: 100 }] } };
    return { dir, scope, snapshot, init: config => makeGuard(config, snapshot, scope) };
}

function legacyState(spent = 0) {
    return { day: '2026-12-29', spent, vouchers: 0, diamonds: 0, runs: 1, lastRunAt: 1,
        lastMessage: '', paused: false, pending: [] };
}

test('food coin floor, locked stacks and daily cap are enforced across restarts', async t => {
    const { init, quote, ok, items } = fixture(t);
    const guard = init();
    assert.equal(await guard.availableCoins(), 12);
    assert.ok(await guard.perform(quote, ok));
    assert.equal(await init().availableCoins(), 2);
    assert.equal(await init().perform(quote, ok), null);
    items[0].locked = true;
    assert.equal(await init('2026-12-30').availableCoins(), 0);
    items[0].locked = false;
    assert.equal(await init('2026-12-30').availableCoins(), 12);
});

test('new coin zero values deny spending while legacy daily zero remains unlimited', async t => {
    const { init, config, quote, ok } = fixture(t);
    config.restaurant_daily_coin_limit = 0;
    config.restaurant_coin_daily = 20;
    config.restaurant_coin_limit = 10;
    config.restaurant_coin_reserve = 5;
    assert.equal(await init().availableCoins(), 10);
    assert.ok(await init().perform({ ...quote, amount: 10 }, ok));

    config.restaurant_coin_daily = 0;
    const disabledDaily = init();
    assert.equal(await disabledDaily.availableCoins(), 0);
    assert.equal(await disabledDaily.perform(quote, ok), null);
    config.restaurant_coin_daily = 20;
    config.restaurant_coin_limit = 0;
    const disabledAction = init();
    assert.equal(await disabledAction.availableCoins(), 0);
    assert.equal(await disabledAction.perform(quote, ok), null);
});

test('zero daily voucher and diamond budgets block purchases even when enabled and stocked', async t => {
    const { init, config } = fixture(t);
    for (const [currency, name] of [[1004, 'diamond'], [1036, 'voucher']]) {
        config[`restaurant_auto_buy_takeout_${name}`] = true;
        config[`restaurant_auto_buy_takeout_${name}_count`] = 1;
        config[`restaurant_${name}_daily`] = 0;
        const quote = { key: `takeout:${name}`, label: name, amount: 1, currency };
        assert.equal(await init().perform(quote, async () => ({
            completed: 1, costs: [{ itemId: currency, amount: 1 }],
        })), null);
    }
});

test('legacy account ledger migrates from inside its directory without losing today’s spending', async t => {
    const { scope, init } = legacyFixture(t);
    fs.mkdirSync(path.dirname(scope.legacyAccount), { recursive: true });
    fs.writeFileSync(scope.legacyAccount, JSON.stringify(legacyState(18)));
    const guard = init({ restaurant_coin_daily: 25, restaurant_coin_limit: 10 });
    assert.equal(await guard.availableCoins(), 7);
    assert.equal(guard.report().spent, 18);
});

test('legacy single-file ledger migrates when the old directory path is a file', async t => {
    const { scope, init } = legacyFixture(t);
    fs.writeFileSync(scope.legacy, JSON.stringify(legacyState(18)));
    const guard = init({ restaurant_daily_coin_limit: 0, restaurant_coin_daily: 25, restaurant_coin_limit: 10 });
    assert.equal(await guard.availableCoins(), 7);
    assert.equal(guard.report().spent, 18);
});

test('existing corrupt legacy ledger blocks migration instead of resetting the quota', async t => {
    const { scope, init } = legacyFixture(t);
    fs.writeFileSync(scope.legacy, '{corrupt legacy ledger');
    assert.throws(() => init({ restaurant_coin_daily: 25, restaurant_coin_limit: 10 }), /读取/);
    assert.equal(fs.existsSync(scope.file), false);
});

test('existing unreadable legacy ledger blocks migration instead of resetting the quota', async t => {
    const { scope, init } = legacyFixture(t);
    fs.mkdirSync(path.dirname(scope.legacyAccount), { recursive: true });
    fs.writeFileSync(scope.legacyAccount, JSON.stringify(legacyState(18)));
    const readFileSync = fs.readFileSync;
    fs.readFileSync = (file, ...args) => {
        if (path.resolve(file) === path.resolve(scope.legacyAccount))
            throw Object.assign(new Error('mock permission denied'), { code: 'EACCES' });
        return readFileSync(file, ...args);
    };
    try {
        assert.throws(() => init({ restaurant_coin_daily: 25, restaurant_coin_limit: 10 }), /读取/);
    } finally {
        fs.readFileSync = readFileSync;
    }
    assert.equal(fs.existsSync(scope.file), false);
});

test('an uncertain write holds only its target; acknowledgement does not refund or execute', async t => {
    const { init, quote, ok } = fixture(t);
    const guard = init();
    await assert.rejects(guard.perform(quote, async () => {
        getAmbientSendContext().onSent('restaurant', 'restock');
        throw Error('timeout');
    }), /timeout/);
    const next = init();
    const pending = next.report().pending;
    assert.equal(pending.length, 1);
    assert.equal(await next.perform({ ...quote, amount: 0 }, ok), null);
    assert.throws(() => next.acknowledge(quote.key));
    next.acknowledge(pending[0].id);
    assert.throws(() => next.acknowledge(pending[0].id));
    assert.equal(init().report().spent, 10);
});

test('rejected and unsent requests do not consume the quota; an excessive charge stops further spending', async t => {
    const { init, quote } = fixture(t);
    const g = init();
    await assert.rejects(g.perform(quote, async () => { throw Error('not sent'); }));
    await assert.rejects(g.perform(quote, async () => {
        getAmbientSendContext().onSent('restaurant', 'buy');
        throw Object.assign(Error('refused'), { name: 'GatewayError', serviceName: 'restaurant', methodName: 'buy' });
    }));
    assert.equal(g.report().spent, 0);
    await assert.rejects(g.perform(quote, async () => ({ completed: 1, costs: [{ itemId: 1034, amount: 15 }] })), /费用/);
    assert.equal(g.report().spent, 15);
    assert.equal(g.report().pending.length, 1);
    assert.equal(await g.availableCoins(), 0);
});

test('medium and large takeout share one daily diamond allowance', async t => {
    const { init, config } = fixture(t);
    config.restaurant_auto_buy_takeout_diamond_count = 1;
    const quote = { key: 'takeout:medium', label: '中份', amount: 8, currency: 1004 };
    const buy = async () => ({ completed: 1, costs: [{ itemId: 1004, amount: 8 }] });
    // 钻石每日额度默认 0，表示禁止自动钻石消费。
    assert.equal(await init().perform(quote, buy), null);
    config.restaurant_auto_buy_takeout_diamond = true;
    config.restaurant_diamond_daily = 16;
    assert.ok(await init().perform(quote, buy));
    assert.equal(await init().perform({ ...quote, key: 'takeout:large' }, buy), null);
    assert.equal(init().report().diamonds, 1);
    assert.ok(await init('2026-12-30').perform(quote, buy));
});

test('option normalization preserves typed values and never turns a false string into permission', () => {
    assert.equal(normalizeOption('restaurant_interval_minutes', 7, 30), 7);
    assert.equal(normalizeOption('restaurant_interval_minutes', 0, 30), 30);
    assert.equal(normalizeOption('restaurant_auto_buy_takeout_diamond', 'false', false), false);
    assert.equal(normalizeOption('restaurant_quiet_start', '72:12', '23:00'), '23:00');
    assert.deepEqual(normalizeOption('restaurant_friend_gids', ['44', '44', '21'], []), ['44', '21']);
    assert.deepEqual(normalizeOption('restaurant_hire_roles', [3, 0, 2, 2], []), [3, 2]);
});

test('real protobuf dish keys, absent states and large dispatch IDs remain unambiguous', () => {
    const root = new (require('protobufjs').Root)().loadSync(path.join(__dirname, '../src/proto/restaurantpb.proto'), { keepCase: true });
    const model = require('../dist/services/restaurant/model');
    const roundTrip = (name, data) => {
        const T = root.lookupType('gamepb.restaurantpb.' + name);
        return T.decode(T.encode(T.fromObject(data)).finish());
    };
    const data = roundTrip('RecipeProgressOverview', { recipes: {
        1901003: { recipe_state: 0 }, 1901004: { dish_id: 1901004 }, 1901005: { dish_id: 1901006, recipe_state: 0 },
    } });
    assert.deepEqual(model.mapRecipeOverview(data).recipes.filter(x => x.notMastered).map(x => x.recipeId), [1901003]);
    const id = '9007199254740999';
    const record = roundTrip('StudyDispatchView', { dispatch_id: id, state: 2, host_gid: 88 });
    assert.equal(model.mapStudyDispatch(record).dispatchId, id);
});

test('restaurant settings save typed partial fields per account without touching farm options', () => {
    const { applyConfigSnapshot, getAutomation } = require('../dist/models/store/account-config');
    const id = 'mock-restaurant-policy';
    const defaultConfig = getAutomation(id);
    assert.equal(defaultConfig.restaurant_interval_minutes, 30);
    assert.equal(defaultConfig.restaurant_auto_enabled, false);
    assert.equal(defaultConfig.restaurant_allow_stock_loss, false);
    assert.equal(defaultConfig.restaurant_auto_buy_takeout_diamond, false);
    const update = automation => applyConfigSnapshot({ automation }, { accountId: id, persist: false });
    update({ restaurant_interval_minutes: 5, restaurant_restock_threshold: 0, restaurant_quiet_start: '23:05',
        restaurant_friend_gids: ['12', '38'], restaurant_hire_roles: [2], restaurant_dish_strategy: 'profit' });
    update({ restaurant_auto_restock: true, restaurant_inventory_first: false });
    assert.equal(getAutomation(id).restaurant_allow_stock_loss, false);
    update({ restaurant_allow_stock_loss: 'true' });
    assert.equal(getAutomation(id).restaurant_allow_stock_loss, false);
    update({ restaurant_allow_stock_loss: true });
    const stored = getAutomation(id);
    assert.equal(stored.restaurant_allow_stock_loss, true);
    assert.equal(getAutomation('other-restaurant').restaurant_allow_stock_loss, false);
    assert.equal(stored.restaurant_auto_restock, true);
    assert.equal(stored.restaurant_interval_minutes, 5);
    assert.equal(stored.restaurant_restock_threshold, 0);
    assert.equal(stored.restaurant_dish_strategy, 'profit');
    assert.equal(stored.restaurant_quiet_start, '23:05');
    assert.equal(stored.farm, defaultConfig.farm);
    assert.deepEqual(stored.restaurant_hire_roles, [2]);
    assert.deepEqual(stored.restaurant_friend_gids, ['12', '38']);
    assert.deepEqual(getAutomation('other-restaurant').restaurant_friend_gids, []);
});
