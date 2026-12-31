import assert from 'node:assert/strict'
import fs from 'node:fs'
import { createRequire } from 'node:module'
import path from 'node:path'
// eslint-disable-next-line test/no-import-node-test -- This project uses the Node.js test runner.
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import { runInNewContext } from 'node:vm'
import { resolveRestaurantCurrencyCounts, RESTAURANT_DIAMOND_ITEM_ID } from '../src/utils/restaurant-currency.ts'

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..')
const read = relative => fs.readFileSync(path.join(ROOT, relative), 'utf8')
const require = createRequire(import.meta.url)
const ts = require('typescript')
const vue = require('vue')

function createDiamondBalanceHarness(currentAccountId, get) {
  const source = read('web/src/composables/useDiamondBalance.ts')
  const { outputText } = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, esModuleInterop: true } })
  const module = { exports: {} }
  const api = { get }
  const account = { currentAccountId }
  const load = (id) => {
    if (id === 'pinia')
      return { storeToRefs: value => ({ currentAccountId: value.currentAccountId }) }
    if (id === '@/api')
      return { __esModule: true, default: api }
    if (id === '@/stores/account')
      return { useAccountStore: () => account }
    return require(id)
  }
  runInNewContext(outputText, { require: load, module, exports: module.exports })
  return () => module.exports.useDiamondBalance()
}

const DEFS = [
  { id: 1034, name: '美食金币' },
  { id: 1004, name: '钻石' },
  { id: 1035, name: '时钟' },
]
const countsOf = tiles => Object.fromEntries(tiles.map(tile => [tile.id, tile.count]))

test('餐厅货币：钻石不在餐厅背包里，数量取钻石余额，未读到时为 null', () => {
  const bag = { virtualItems: [{ itemId: 1034, count: 120 }, { itemId: 1035, count: 3600 }] }
  assert.equal(RESTAURANT_DIAMOND_ITEM_ID, 1004)
  assert.deepEqual(countsOf(resolveRestaurantCurrencyCounts(DEFS, bag, 88)), { 1034: 120, 1004: 88, 1035: 3600 })
  assert.deepEqual(countsOf(resolveRestaurantCurrencyCounts(DEFS, bag, null)), { 1034: 120, 1004: null, 1035: 3600 }, '钻石未读到不显示成 0')
  assert.equal(countsOf(resolveRestaurantCurrencyCounts(DEFS, bag, 0))[1004], 0, '0 是有效余额')
})

test('餐厅货币：背包没读到时背包货币为 null，读到但没有该货币时为 0', () => {
  assert.deepEqual(countsOf(resolveRestaurantCurrencyCounts(DEFS, null, 5)), { 1034: null, 1004: 5, 1035: null })
  assert.deepEqual(countsOf(resolveRestaurantCurrencyCounts(DEFS, { items: [] }, 5)), { 1034: 0, 1004: 5, 1035: 0 })
  const legacy = { allItems: [{ id: 1034, count: 7 }] }
  assert.equal(countsOf(resolveRestaurantCurrencyCounts(DEFS, legacy, 5))[1034], 7, '兼容 allItems 与 id 字段')
})

test('餐厅页货币总览与商城余额接上钻石余额接口，未知数量显示破折号', () => {
  const page = read('web/src/views/Restaurant.vue')
  assert.match(page, /useDiamondBalance\(\)/)
  assert.match(page, /resolveRestaurantCurrencyCounts\(CURRENCY_DEFS, state\.value\?\.bagError \? null : state\.value\?\.bag \?\? null, diamond\.value\)/, '仓库读取失败时余额未知')
  assert.match(page, /item\.count === null \? '—'/)
  assert.match(page, /watch\(\(\) => state\.value\?\.fetchedAt, \(\) => \{\s*void refreshDiamond\(\)/)
  const composable = read('web/src/composables/useDiamondBalance.ts')
  assert.match(composable, /api\.get\('\/api\/diamond'/)
  assert.match(composable, /DIAMOND_TTL_MS = 30_000/)
})

test('餐厅页面重挂会复用同账号的未完成钻石请求，并同步结果', async () => {
  const pending = []
  const get = (url, options) => {
    pending.push({ url, options })
    return new Promise((resolve) => {
      pending.at(-1).resolve = resolve
    })
  }
  const accountId = vue.ref('account-a')
  const useBalance = createDiamondBalanceHarness(accountId, get)
  const first = vue.effectScope()
  first.run(() => {
    useBalance()
  })
  await Promise.resolve()
  assert.equal(pending.length, 1)
  first.stop()

  let secondDiamond
  const second = vue.effectScope()
  second.run(() => {
    secondDiamond = useBalance().diamond
  })
  await Promise.resolve()
  assert.equal(pending.length, 1, '同账号页面切换时不重复请求')
  pending[0].resolve({ data: { ok: true, data: { diamond: 36 } } })
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(secondDiamond.value, 36, '正在显示的新页面收到迟到请求结果')
  second.stop()
})

test('多页面共享钻石余额，但不会把旧账号响应套到新账号', async () => {
  const selectedAccount = vue.ref('account-a')
  const pending = []
  const get = (url, options) => {
    pending.push({ accountId: options.headers['x-account-id'] })
    return new Promise((resolve) => {
      pending.at(-1).resolve = resolve
    })
  }
  const useBalance = createDiamondBalanceHarness(selectedAccount, get)
  const first = vue.effectScope()
  let firstDiamond
  first.run(() => {
    firstDiamond = useBalance().diamond
  })
  await Promise.resolve()
  selectedAccount.value = 'account-b'
  await vue.nextTick()
  const second = vue.effectScope()
  let secondDiamond
  second.run(() => {
    secondDiamond = useBalance().diamond
  })
  await Promise.resolve()
  assert.deepEqual(pending.map(request => request.accountId), ['account-a', 'account-b'])
  pending[1].resolve({ data: { ok: true, data: { diamond: 9 } } })
  await new Promise(resolve => setImmediate(resolve))
  pending[0].resolve({ data: { ok: true, data: { diamond: 64 } } })
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(secondDiamond.value, 9)
  assert.equal(firstDiamond.value, 9, '所有仍挂载页面均随当前账号显示共享余额')
  second.stop()
  first.stop()
})
