import { requireOwner } from "@/lib/auth";
import { createAdminClient } from "@/lib/supabase/admin";
import { listTeam } from "@/lib/team";
import { PageHeader } from "../ui";
import { TeamView } from "./team-view";

// Owner only: who can sign in to the dashboard, and as what.
export default async function TeamPage() {
  const me = await requireOwner();
  const team = await listTeam(createAdminClient());
  return (
    <div>
      <PageHeader eyebrow="Settings" title="Team" />
      <p className="mb-5 max-w-2xl text-sm text-muted">
        <b>Owners</b> can do everything, including managing this team. <b>Staff</b> handle the daily work: leads, the Inbox, agreements, clients and
        consultations. Deactivated people can no longer sign in; everything they did stays on record.
      </p>
      <TeamView team={team} meId={me.id} />
    </div>
  );
}
