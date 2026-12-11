// Shared editable schedule list, used by the per-plug desired editor and
// the group schedule editor. Schedules are usually pairs — turn on at X,
// turn off at Y — so adjacent on/off entries are rendered as a single
// pair card. Unpaired entries render as standalone rows.
import { ActionIcon, Button, Group, SegmentedControl, Switch } from '@mantine/core'
import { DAY_NAMES, type Schedule } from './api'

interface Props {
  schedules: Schedule[]
  onChange: (schedules: Schedule[]) => void
}

const DAY_INITIALS = ['M', 'T', 'W', 'T', 'F', 'S', 'S']
const ALL_DAYS = [true, true, true, true, true, true, true]
const WEEKDAYS = [true, true, true, true, true, false, false]

type DisplayItem =
  | { kind: 'pair'; onIdx: number; offIdx: number }
  | { kind: 'single'; idx: number }

// Walk the flat schedule list; an 'on' immediately followed by an 'off'
// forms a pair card, anything else is standalone.
function toItems(schedules: Schedule[]): DisplayItem[] {
  const items: DisplayItem[] = []
  let i = 0
  while (i < schedules.length) {
    if (schedules[i].action === 'on' && schedules[i + 1]?.action === 'off') {
      items.push({ kind: 'pair', onIdx: i, offIdx: i + 1 })
      i += 2
    } else {
      items.push({ kind: 'single', idx: i })
      i += 1
    }
  }
  return items
}

function hhmm(s: { hour: number; minute: number }): string {
  return `${String(s.hour).padStart(2, '0')}:${String(s.minute).padStart(2, '0')}`
}

function setTime(s: Schedule, value: string): Schedule {
  const [h, m] = value.split(':').map(Number)
  if (Number.isNaN(h) || Number.isNaN(m)) return s
  return { ...s, hour: h, minute: m }
}

// DayToggles is a 7-button weekday selector sized for thumbs: full-width
// 40px-tall buttons with small "all" / "week" quick presets.
function DayToggles({
  weekdays,
  onChange,
}: {
  weekdays: boolean[]
  onChange: (weekdays: boolean[]) => void
}) {
  return (
    <div className="flex items-stretch gap-1.5">
      <div className="flex min-w-0 flex-1 gap-1">
        {DAY_INITIALS.map((initial, d) => (
          <button
            key={d}
            type="button"
            aria-label={DAY_NAMES[d]}
            aria-pressed={weekdays[d]}
            onClick={() => onChange(weekdays.map((v, j) => (j === d ? !v : v)))}
            className={`h-10 min-w-0 flex-1 rounded-lg text-sm font-semibold transition-colors ${
              weekdays[d]
                ? 'bg-[var(--mantine-color-grape-6)] text-white'
                : 'bg-zinc-800 text-zinc-400'
            }`}
          >
            {initial}
          </button>
        ))}
      </div>
      <div className="flex flex-col justify-center gap-0.5">
        <button
          type="button"
          onClick={() => onChange([...ALL_DAYS])}
          className="rounded px-1.5 py-0.5 text-[10px] text-zinc-500 hover:text-zinc-300"
        >
          all
        </button>
        <button
          type="button"
          onClick={() => onChange([...WEEKDAYS])}
          className="rounded px-1.5 py-0.5 text-[10px] text-zinc-500 hover:text-zinc-300"
        >
          week
        </button>
      </div>
    </div>
  )
}

// TimeField is a labelled native time input; text-base keeps iOS from
// zooming the page on focus.
function TimeField({
  label,
  value,
  onChange,
}: {
  label: string
  value: { hour: number; minute: number }
  onChange: (value: string) => void
}) {
  return (
    <label className="flex min-w-0 flex-1 items-center gap-2">
      <span className="w-8 shrink-0 text-xs font-semibold uppercase tracking-wide text-zinc-500">
        {label}
      </span>
      <input
        type="time"
        className="min-w-0 flex-1 rounded-lg border border-zinc-700 bg-zinc-900 px-2 py-2 text-base"
        value={hhmm(value)}
        onChange={(e) => onChange(e.target.value)}
      />
    </label>
  )
}

export default function ScheduleEditor({ schedules, onChange }: Props) {
  const removeAt = (idxs: number[]) =>
    onChange(schedules.filter((_, j) => !idxs.includes(j)))

  const updatePair = (onIdx: number, offIdx: number, patch: (on: Schedule, off: Schedule) => [Schedule, Schedule]) => {
    const [nextOn, nextOff] = patch(schedules[onIdx], schedules[offIdx])
    onChange(schedules.map((s, j) => (j === onIdx ? nextOn : j === offIdx ? nextOff : s)))
  }

  return (
    <section className="flex flex-col gap-3">
      {toItems(schedules).map((item) =>
        item.kind === 'pair' ? (
          <div key={`pair-${item.onIdx}`} className="flex flex-col gap-3 rounded-xl border border-zinc-800 bg-zinc-900/40 p-3">
            <Group gap="sm" wrap="nowrap">
              <Switch
                size="sm"
                label="enabled"
                checked={schedules[item.onIdx].enabled && schedules[item.offIdx].enabled}
                onChange={(e) => {
                  const enabled = e.currentTarget.checked
                  updatePair(item.onIdx, item.offIdx, (on, off) => [{ ...on, enabled }, { ...off, enabled }])
                }}
              />
              <ActionIcon
                variant="subtle"
                color="red"
                size="lg"
                ml="auto"
                aria-label="remove pair"
                onClick={() => removeAt([item.onIdx, item.offIdx])}
              >
                ✕
              </ActionIcon>
            </Group>
            <div className="flex flex-col gap-2 sm:flex-row">
              <TimeField
                label="on"
                value={schedules[item.onIdx]}
                onChange={(v) =>
                  updatePair(item.onIdx, item.offIdx, (on, off) => [setTime(on, v), off])
                }
              />
              <TimeField
                label="off"
                value={schedules[item.offIdx]}
                onChange={(v) =>
                  updatePair(item.onIdx, item.offIdx, (on, off) => [on, setTime(off, v)])
                }
              />
            </div>
            <DayToggles
              weekdays={schedules[item.onIdx].weekdays}
              onChange={(weekdays) =>
                updatePair(item.onIdx, item.offIdx, (on, off) => [
                  { ...on, weekdays },
                  { ...off, weekdays },
                ])
              }
            />
          </div>
        ) : (
          <div key={`single-${item.idx}`} className="flex flex-col gap-3 rounded-xl border border-zinc-800 bg-zinc-900/40 p-3">
            <Group gap="sm" wrap="nowrap">
              <SegmentedControl
                size="xs"
                value={schedules[item.idx].action}
                onChange={(v) =>
                  onChange(
                    schedules.map((s, j) =>
                      j === item.idx ? { ...s, action: v as Schedule['action'] } : s,
                    ),
                  )
                }
                data={[
                  { label: 'on', value: 'on' },
                  { label: 'off', value: 'off' },
                ]}
              />
              <Switch
                size="sm"
                label="enabled"
                checked={schedules[item.idx].enabled}
                onChange={(e) =>
                  onChange(
                    schedules.map((s, j) =>
                      j === item.idx ? { ...s, enabled: e.currentTarget.checked } : s,
                    ),
                  )
                }
              />
              <ActionIcon
                variant="subtle"
                color="red"
                size="lg"
                ml="auto"
                aria-label="remove schedule"
                onClick={() => removeAt([item.idx])}
              >
                ✕
              </ActionIcon>
            </Group>
            <TimeField
              label={schedules[item.idx].action}
              value={schedules[item.idx]}
              onChange={(v) =>
                onChange(schedules.map((s, j) => (j === item.idx ? setTime(s, v) : s)))
              }
            />
            <DayToggles
              weekdays={schedules[item.idx].weekdays}
              onChange={(weekdays) =>
                onChange(schedules.map((s, j) => (j === item.idx ? { ...s, weekdays } : s)))
              }
            />
          </div>
        ),
      )}
      <Group gap="sm">
        <Button
          variant="light"
          onClick={() =>
            onChange([
              ...schedules,
              {
                action: 'on',
                hour: 7,
                minute: 0,
                second: 0,
                weekdays: [...ALL_DAYS],
                enabled: true,
              },
              {
                action: 'off',
                hour: 22,
                minute: 0,
                second: 0,
                weekdays: [...ALL_DAYS],
                enabled: true,
              },
            ])
          }
        >
          + add on/off pair
        </Button>
        <Button
          size="xs"
          variant="subtle"
          color="gray"
          onClick={() =>
            onChange([
              ...schedules,
              {
                action: 'on',
                hour: 8,
                minute: 0,
                second: 0,
                weekdays: [...ALL_DAYS],
                enabled: true,
              },
            ])
          }
        >
          + single
        </Button>
      </Group>
    </section>
  )
}