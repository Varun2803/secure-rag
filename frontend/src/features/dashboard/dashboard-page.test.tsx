import { cleanup, render, screen } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { afterEach, describe, expect, it } from 'vitest'
import { ActiveTenantContext } from '@/features/tenants/active-tenant-context'
import type { ActiveTenantContextValue } from '@/features/tenants/active-tenant-context'
import type { TenantRole } from '@/features/tenants/api'
import { DashboardPage } from './dashboard-page'

afterEach(() => cleanup())

const tenant = {
  id: '11111111-1111-4111-8111-111111111111',
  name: 'Tenant Overview',
  slug: 'tenant-overview',
  description: null,
  is_active: true,
  created_at: '2026-11-21T10:00:00Z',
  updated_at: '2026-11-21T10:00:00Z',
}

function renderDashboard(role: TenantRole | null) {
  const activeTenant = role ? { tenant, role, joined_at: tenant.created_at } : null
  const value: ActiveTenantContextValue = {
    tenants: activeTenant ? [activeTenant] : [],
    activeTenant,
    isTenantsLoading: false,
    tenantsError: false,
    unavailableTenantNotice: false,
    isSwitchingTenant: false,
    refreshTenants: async () => [],
    selectTenant: async () => undefined,
    clearUnavailableTenant: () => undefined,
  }
  return render(
    <MemoryRouter>
      <ActiveTenantContext.Provider value={value}>
        <DashboardPage />
      </ActiveTenantContext.Provider>
    </MemoryRouter>,
  )
}

describe('dashboard overview', () => {
  it('prompts to select a tenant when no active tenant is chosen', () => {
    renderDashboard(null)
    expect(screen.getByRole('heading', { name: 'Dashboard' })).toBeInTheDocument()
    expect(screen.getByText(/Select an active tenant/)).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Go to tenant workspace' })).toHaveAttribute('href', '/')
  })

  it.each(['OWNER', 'ADMIN'] as const)('shows Memberships card for %s role', (role) => {
    renderDashboard(role)
    expect(screen.getByText('Tenant Overview')).toBeInTheDocument()
    expect(screen.getByRole('link', { name: /Documents/ })).toHaveAttribute('href', '/documents')
    expect(screen.getByRole('link', { name: /Knowledge/ })).toHaveAttribute('href', '/knowledge')
    expect(screen.getByRole('link', { name: /Tenant workspace/ })).toHaveAttribute('href', '/')
    expect(screen.getByRole('link', { name: /Memberships/ })).toHaveAttribute('href', '/memberships')
  })

  it.each(['HR', 'MANAGER', 'EMPLOYEE'] as const)('hides Memberships card for %s role', (role) => {
    renderDashboard(role)
    expect(screen.getByRole('link', { name: /Documents/ })).toBeInTheDocument()
    expect(screen.queryByRole('link', { name: /Memberships/ })).not.toBeInTheDocument()
  })
})
