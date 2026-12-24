import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import { MantineProvider } from '@mantine/core'
import Matter from './Matter'

function renderWith(status: unknown) {
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => new Response(JSON.stringify(status), { status: 200 })),
  )
  return render(
    <MantineProvider>
      <Matter />
    </MantineProvider>,
  )
}

describe('Matter', () => {
  afterEach(() => cleanup())

  beforeEach(() => {
    if (!window.matchMedia) {
      window.matchMedia = ((query: string) => ({
        matches: false,
        media: query,
        onchange: null,
        addListener: () => {},
        removeListener: () => {},
        addEventListener: () => {},
        removeEventListener: () => {},
        dispatchEvent: () => false,
      })) as unknown as typeof window.matchMedia
    }
  })

  it('shows the code and QR while not commissioned', async () => {
    renderWith({
      enabled: true,
      name: 'Zuli Bridge',
      commissioned: false,
      fabrics: 0,
      manual_code: '1372-771-7515',
      qr_payload: 'MT:Y.K904QI14Y6-451N00',
      plugs: 3,
    })
    await waitFor(() => expect(screen.getByTestId('matter-code').textContent).toBe('1372-771-7515'))
    expect(screen.getByText('not commissioned')).toBeTruthy()
    expect(screen.getByRole('img').getAttribute('src')).toBe('/api/matter/qr.svg')
  })

  it('explains sharing once commissioned', async () => {
    renderWith({ enabled: true, name: 'Zuli Bridge', commissioned: true, fabrics: 2, plugs: 3 })
    await waitFor(() => expect(screen.getByText('commissioned')).toBeTruthy())
    expect(screen.queryByRole('img')).toBeNull()
    expect(screen.getByText(/Linked Matter apps/)).toBeTruthy()
  })

  it('explains how to start the bridge', async () => {
    renderWith({ enabled: false, commissioned: false, fabrics: 0, plugs: 0, error: 'Matter bridge not running' })
    await waitFor(() => expect(screen.getByText(/Matter bridge is not running/)).toBeTruthy())
  })
})
