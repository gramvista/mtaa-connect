import { notFound } from 'next/navigation';
import { z } from 'zod';
import { requireAgent } from '@/features/auth/context';
import { locationPath } from '@/features/residents/locations';
import { ResidentForm } from '@/components/admin/resident-form';
import { saveOwnResident } from '@/features/residents/actions';
import { adminText as t } from '@/i18n/admin';
import type { Resident } from '@/types/domain';

export default async function EditOwnResident({ params }: { params: Promise<{ id: string }> }) {
  const { db, profile, assignments } = await requireAgent();
  const { id } = await params;
  if (!z.uuid().safeParse(id).success) notFound();
  const [{ data, error }, { data: occupations, error: occupationError }] = await Promise.all([
    db.from('resident_directory').select('*').eq('id', id).eq('created_by', profile.id).single(),
    db.from('occupations').select('code,name,requires_detail,sort_order').eq('status', 'active').order('sort_order').limit(100),
  ]);
  if (error || !data || occupationError) notFound();
  const resident = data as unknown as Resident;
  if (!assignments.some(item => item.mtaa_id === resident.mtaa_id)) notFound();
  const path = await locationPath(db, resident.mtaa_id, resident.balozi_area_id);
  return <><h1 className="text-2xl font-bold">{t.editResident}</h1><p className="mb-4 text-sm text-muted-foreground">{t.agentOwnEditHelp}</p><ResidentForm resident={resident} initialPath={path} occupations={occupations ?? []} superAdmin={false} saveAction={saveOwnResident} returnPath="/agent" allowLocationCreate={false} /></>;
}
