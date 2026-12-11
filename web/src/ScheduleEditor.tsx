// Shared editable schedule list, used by the per-plug desired editor and
// the group schedule editor.
import { ActionIcon, Button, Checkbox, Group, SegmentedControl, Switch } from '@mantine/core'
import { DAY_NAMES, type Schedule } from './api'

interface Props {
  schedules: Schedule[]
  onChange: (schedules: Schedule[]) => void
}

function defaultSchedule(): Schedule {
  return {
    action: 'off',
    hour: 8,
    minute: 0,
    second: 0,
    weekdays: [true, true, true, true, true, true, true],
    enabled: true,
  }
}

function hhmm(s: { hour: number; minute: number }): string {
  return `${String(s.hour).padStart(2, '0')}:${String(s.minute).padStart(2, '0')}`
}

export default function ScheduleEditor({ schedules, onChange }: Props) {
  const updateSchedule = (i: number, patch: Partial<Schedule>) =>
    onChange(schedules.map((s, j) => (j === i ? { ...s, ...patch } : s)))

  return (
    <section className="flex flex-col gap-3">
      {schedules.map((s, i) => (
        <div key={i} className="flex flex-col gap-2 rounded-lg border border-zinc-800 p-3">
          <Group gap="sm" wrap="wrap">
            <SegmentedControl
              size="xs"
              value={s.action}
              onChange={(v) => updateSchedule(i, { action: v as Schedule['action'] })}
              data={[
                { label: 'on', value: 'on' },
                { label: 'off', value: 'off' },
              ]}
            />
            <input
              type="time"
              className="rounded border border-zinc-700 bg-zinc-900 px-2 py-1 text-sm"
              value={hhmm(s)}
              onChange={(e) => {
                const [h, m] = e.target.value.split(':').map(Number)
                if (!Number.isNaN(h) && !Number.isNaN(m)) {
                  updateSchedule(i, { hour: h, minute: m })
                }
              }}
            />
            <Switch
              size="sm"
              label="enabled"
              checked={s.enabled}
              onChange={(e) => updateSchedule(i, { enabled: e.currentTarget.checked })}
            />
            <ActionIcon
              variant="subtle"
              color="red"
              ml="auto"
              onClick={() => onChange(schedules.filter((_, j) => j !== i))}
            >
              ✕
            </ActionIcon>
          </Group>
          <Group gap={4} wrap="wrap">
            {s.weekdays.map((on, d) => (
              <Checkbox
                key={d}
                size="xs"
                label={DAY_NAMES[d]}
                checked={on}
                onChange={(e) => {
                  const weekdays = s.weekdays.map((v, j) => (j === d ? e.currentTarget.checked : v))
                  updateSchedule(i, { weekdays })
                }}
              />
            ))}
          </Group>
        </div>
      ))}
      <Button
        size="xs"
        variant="light"
        w="fit"
        onClick={() => onChange([...schedules, defaultSchedule()])}
      >
        + add schedule
      </Button>
    </section>
  )
}