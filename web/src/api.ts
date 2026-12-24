// Typed client for the zuliserver REST API (see ../api/openapi.yaml).

export interface Plug {
  key: string
  name: string
  serial?: string
  addr: string
  last_seen: string
  connected: boolean
  rssi: number
  advertised: boolean
  /** Last known on/off state; null until the plug has been connected once. */
  power: boolean | null
}

export interface DeviceSchedule {
  action: number // 1 = on, 2 = off
  hour: number
  minute: number
  second: number
  weekdays: number // Sunday-first bitmask, 0x7f = every day
  enabled: boolean
  schedule_id: number
}

export interface Power {
  current_ma: number
  power_mw: number
  pf_milli: number
}

export interface SyncReport {
  schedules_added: string[] | null
  schedules_removed: string[] | null
  clock_set: boolean
  brightness_set: number
}

/** Cached live state of one connected plug. */
export interface LiveInfo {
  key: string
  name?: string
  serial?: string
  on: boolean
  brightness: number
  mode: number
  version?: string
  schedules?: DeviceSchedule[] | null
  config_brightness?: number | null
  clock?: string
  power?: Power | null
  last_sync?: SyncReport | null
  last_error?: string
  /** Stored desired state differs from what is on the plug (or unknown). */
  diverged: boolean
}

export interface Snapshot {
  /** True while any plug holds a live BLE link. */
  connected: boolean
  /** Live state per connected plug, keyed by registry key. */
  live: Record<string, LiveInfo>
  scanning: boolean
}

export interface Group {
  name: string
  members: string[] // registry keys of member plugs
  schedules: Schedule[]
  updated_at?: string
}

export interface GroupResult {
  member: string
  name: string
  ok: boolean
  error?: string
}

export interface State {
  plugs: Plug[]
  snapshot: Snapshot
  auto: boolean
  auto_note?: string
  sync?: SyncReport | null
  groups: Group[]
}

/** Apple HomeKit bridge status (GET /api/homekit). */
export interface HomeKitStatus {
  /** The server runs with -homekit. */
  enabled: boolean
  name?: string
  paired: boolean
  /** "123-45-678" */
  setup_code?: string
  /** X-HM:// payload of the setup QR code */
  setup_uri?: string
  /** Plugs published through the bridge. */
  accessories: number
}

/** Matter bridge status (GET /api/matter), for Google Home pairing. */
export interface MatterStatus {
  /** The bridge process answered. */
  enabled: boolean
  name?: string
  commissioned: boolean
  /** Controllers the bridge is commissioned to. */
  fabrics: number
  /** "1234-567-8901" */
  manual_code?: string
  /** MT: payload of the setup QR code */
  qr_payload?: string
  plugs: number
  vendor_id?: number
  product_id?: number
  /** Why the bridge is unavailable. */
  error?: string
}

export type ScheduleAction = 'on' | 'off'

export interface Schedule {
  action: ScheduleAction
  hour: number
  minute: number
  second: number
  weekdays: boolean[] // Monday-first
  enabled: boolean
}

export interface DesiredState {
  schedules: Schedule[]
  brightness: number
  clock_sync: boolean
  updated_at?: string
}

export const DAY_NAMES = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun']

async function request<T>(method: string, path: string, body?: unknown): Promise<T> {
  const res = await fetch(path, {
    method,
    headers: body !== undefined ? { 'Content-Type': 'application/json' } : undefined,
    body: body !== undefined ? JSON.stringify(body) : undefined,
  })
  if (!res.ok) {
    let msg = `${res.status} ${res.statusText}`
    try {
      const j = (await res.json()) as { error?: string }
      if (j.error) msg = j.error
    } catch {
      /* keep default */
    }
    throw new Error(msg)
  }
  return (await res.json()) as T
}

export const api = {
  getState: () => request<State>('GET', '/api/state'),
  connect: (key: string) => request<State>('POST', `/api/plugs/${encodeURIComponent(key)}/connect`),
  disconnect: (key: string) => request<State>('POST', `/api/plugs/${encodeURIComponent(key)}/disconnect`),
  on: (key: string, brightness?: number) =>
    request<State>('POST', `/api/plugs/${encodeURIComponent(key)}/on`, brightness === undefined ? {} : { brightness }),
  off: (key: string) => request<State>('POST', `/api/plugs/${encodeURIComponent(key)}/off`),
  /** Turn the plug on or off; the server connects it first if it has no link (link is kept). */
  plugPower: (key: string, on: boolean) =>
    request<State>('POST', `/api/plugs/${encodeURIComponent(key)}/power`, { on }),
  refresh: (key: string) => request<State>('POST', `/api/plugs/${encodeURIComponent(key)}/refresh`),
  deviceSchedules: (key: string) =>
    request<{ schedules: DeviceSchedule[] }>('GET', `/api/plugs/${encodeURIComponent(key)}/device-schedules`),
  getDesired: (key: string) =>
    request<{ state: DesiredState; stored: boolean }>('GET', `/api/plugs/${encodeURIComponent(key)}/desired`),
  putDesired: (key: string, state: DesiredState) =>
    request<{ state: DesiredState; stored: boolean }>(
      'PUT',
      `/api/plugs/${encodeURIComponent(key)}/desired`,
      state,
    ),
  sync: (key: string) => request<State>('POST', `/api/plugs/${encodeURIComponent(key)}/sync`),
  getHomeKit: () => request<HomeKitStatus>('GET', '/api/homekit'),
  getMatter: () => request<MatterStatus>('GET', '/api/matter'),
  setAuto: (enabled: boolean) => request<State>('PUT', '/api/auto', { enabled }),
  rename: (key: string, name: string) =>
    request<State>('PUT', `/api/plugs/${encodeURIComponent(key)}/name`, { name }),
  setPlugGroup: (key: string, group: string | null) =>
    request<State>('PUT', `/api/plugs/${encodeURIComponent(key)}/group`, { group }),
  createGroup: (name: string) =>
    request<{ group: Group; state: State }>('POST', '/api/groups', { name }),
  deleteGroup: (name: string) => request<State>('DELETE', `/api/groups/${encodeURIComponent(name)}`),
  putGroupSchedules: (name: string, schedules: Schedule[]) =>
    request<{ results: GroupResult[]; state: State }>(
      'PUT',
      `/api/groups/${encodeURIComponent(name)}/schedules`,
      { schedules },
    ),
  groupPower: (name: string, on: boolean) =>
    request<{ results: GroupResult[]; state: State }>(
      'POST',
      `/api/groups/${encodeURIComponent(name)}/${on ? 'on' : 'off'}`,
    ),
}

// subscribeSSE opens the live event stream and calls back on each state push.
// Returns an unsubscribe function.
export function subscribeSSE(onState: (s: State) => void): () => void {
  const es = new EventSource('/api/events')
  es.addEventListener('state', (e: MessageEvent) => {
    try {
      onState(JSON.parse(e.data) as State)
    } catch {
      /* ignore malformed frame */
    }
  })
  return () => es.close()
}

export function timeAgo(iso: string): string {
  const then = new Date(iso).getTime()
  if (Number.isNaN(then)) return ''
  const s = Math.max(0, Math.round((Date.now() - then) / 1000))
  if (s < 60) return `${s}s ago`
  if (s < 3600) return `${Math.floor(s / 60)}m ago`
  if (s < 86400) return `${Math.floor(s / 3600)}h ago`
  return `${Math.floor(s / 86400)}d ago`
}