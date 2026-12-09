import { FileText, Search, Settings, Users } from 'lucide-react'
import { Link } from 'react-router-dom'
import { Badge } from '@/components/ui/badge'
import { Card, CardDescription, CardHeader, CardTitle } from '@/components/ui/card'
import { GlobalLoading } from '@/components/shared/global-loading'
import { useActiveTenant } from '@/features/tenants/active-tenant-context'

const workspaceActions = [
  {
    to: '/documents',
    title: 'Documents',
    description: 'Upload PDFs and review persisted processing status.',
    icon: FileText,
  },
  {
    to: '/knowledge',
    title: 'Knowledge',
    description: 'Search authorized excerpts or ask grounded questions.',
    icon: Search,
  },
  {
    to: '/',
    title: 'Tenant workspace',
    description: 'Review tenant details and update the workspace.',
    icon: Settings,
  },
]

export function DashboardPage() {
  const { activeTenant, isSwitchingTenant } = useActiveTenant()

  if (isSwitchingTenant) return <GlobalLoading label="Switching tenant workspace" />
  if (!activeTenant) {
    return (
      <div className="space-y-5">
        <header>
          <h1 className="text-3xl font-semibold tracking-tight">Dashboard</h1>
          <p className="mt-2 text-sm text-muted-foreground">Select an active tenant to see its workspace overview.</p>
        </header>
        <Link className="font-medium text-primary hover:underline" to="/">Go to tenant workspace</Link>
      </div>
    )
  }

  const canManageMemberships = ['OWNER', 'ADMIN'].includes(activeTenant.role)

  return (
    <div className="space-y-7">
      <header>
        <p className="text-xs font-semibold uppercase tracking-[0.16em] text-primary">{activeTenant.tenant.name}</p>
        <h1 className="mt-2 text-3xl font-semibold tracking-tight">Dashboard</h1>
        <p className="mt-2 text-sm text-muted-foreground">Your tenant-aware SecureRAG workspace overview.</p>
        <div className="mt-4 flex flex-wrap items-center gap-2">
          <span className="text-sm text-muted-foreground">Membership role</span>
          <Badge variant="secondary">{activeTenant.role}</Badge>
        </div>
      </header>

      <div className="grid gap-4 md:grid-cols-2">
        {workspaceActions.map(({ to, title, description, icon: Icon }) => (
          <Link key={title} to={to} className="group rounded-xl outline-none focus-visible:ring-2 focus-visible:ring-ring">
            <Card className="h-full transition-colors group-hover:border-primary/50">
              <CardHeader>
                <span className="mb-2 flex size-10 items-center justify-center rounded-xl bg-accent text-primary">
                  <Icon aria-hidden="true" className="size-5" />
                </span>
                <CardTitle>{title}</CardTitle>
                <CardDescription>{description}</CardDescription>
              </CardHeader>
            </Card>
          </Link>
        ))}

        {canManageMemberships && (
          <Link to="/memberships" className="group rounded-xl outline-none focus-visible:ring-2 focus-visible:ring-ring">
            <Card className="h-full transition-colors group-hover:border-primary/50">
              <CardHeader>
                <span className="mb-2 flex size-10 items-center justify-center rounded-xl bg-accent text-primary">
                  <Users aria-hidden="true" className="size-5" />
                </span>
                <CardTitle>Memberships</CardTitle>
                <CardDescription>Add users and manage tenant-specific roles.</CardDescription>
              </CardHeader>
            </Card>
          </Link>
        )}
      </div>
    </div>
  )
}
