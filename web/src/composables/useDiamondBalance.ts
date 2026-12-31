import { storeToRefs } from 'pinia'
import { computed, ref, watch } from 'vue'
import api from '@/api'
import { useAccountStore } from '@/stores/account'

/** 钻石余额走充值接口，与农场概览、商城一样节流 30s。 */
const DIAMOND_TTL_MS = 30_000

// 共享状态放在模块级，避免餐厅侧栏切页时重复请求，并确保同账号挂载的页面接收同一次更新。
const balances = new Map<string, { value: ReturnType<typeof ref<number | null>>, fetchedAt: number, request?: Promise<void> }>()

/**
 * 钻石不在任何场景背包里，只能单独查 pay 服务。
 * 未读到或查询失败时保持 null（页面显示破折号），切换账号先清空，不把上个账号的余额留在新账号上。
 */
export function useDiamondBalance() {
  const { currentAccountId } = storeToRefs(useAccountStore())
  const selectedAccountId = ref(String(currentAccountId.value || ''))
  const balanceFor = (accountId: string) => {
    let balance = balances.get(accountId)
    if (!balance) {
      balance = { value: ref<number | null>(null), fetchedAt: 0 }
      balances.set(accountId, balance)
    }
    return balance
  }
  const diamond = computed(() => selectedAccountId.value ? balanceFor(selectedAccountId.value).value.value ?? null : null)

  async function refresh(force = false) {
    const id = String(currentAccountId.value || '')
    if (!id)
      return
    const balance = balanceFor(id)
    if (!force && (balance.request || Date.now() - balance.fetchedAt < DIAMOND_TTL_MS))
      return balance.request

    const request = (async () => {
      try {
        const { data } = await api.get('/api/diamond', {
          headers: { 'x-account-id': id },
          skipErrorToast: true,
        } as any)
        if (data?.ok && typeof data.data?.diamond === 'number') {
          balance.value.value = data.data.diamond
          balance.fetchedAt = Date.now()
        }
      }
      catch {
        // 账号未运行时 worker 不可用，下次刷新时立即重试。
        balance.fetchedAt = 0
      }
    })()
    balance.request = request
    try {
      await request
    }
    finally {
      if (balance.request === request)
        balance.request = undefined
    }
  }

  watch(currentAccountId, (id) => {
    selectedAccountId.value = String(id || '')
    if (selectedAccountId.value)
      void refresh()
  }, { immediate: true })

  return { diamond, refresh }
}
