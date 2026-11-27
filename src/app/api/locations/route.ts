import { NextRequest } from 'next/server';
import { z } from 'zod';
import { requireAdmin, requireStaff, requireAgent } from '@/features/auth/context';
import { locationPath } from '@/features/residents/locations';

export async function GET(request:NextRequest) {
 const {profile}=await requireStaff();
 const agent=profile.role==='agent'?await requireAgent():null;
 const db=agent?agent.db:(await requireAdmin()).db;
 const kind=z.enum(['regions','districts','wards','mitaa','balozi_areas','categories','grouping_fields','grouping_values','grouping_bundle']).safeParse(request.nextUrl.searchParams.get('kind'));
 const parent=request.nextUrl.searchParams.get('parent');
 const agentMitaas=agent?.assignments.map(item=>item.mtaa_id)||[];
 const mapping={regions:null,districts:'region_id',wards:'district_id',mitaa:'ward_id',balozi_areas:'mtaa_id',categories:'mtaa_id',grouping_fields:'mtaa_id',grouping_values:'field_id',grouping_bundle:'mtaa_id'} as const;
 if(!kind.success) return Response.json({error:'Invalid kind'},{status:400});
 const table=kind.data;
 if(table==='grouping_bundle'){
  if(!z.uuid().safeParse(parent).success||profile.role==='mtaa_admin'&&profile.mtaa_id!==parent||profile.role==='agent'&&!agentMitaas.includes(parent||''))return Response.json({fields:[],values:[]});
  const {data:fields,error:fieldError}=await db.from('grouping_fields').select('id,mtaa_id,name,status').or(`mtaa_id.is.null,mtaa_id.eq.${parent}`).eq('status','active').order('name').limit(100);
  if(fieldError)return Response.json({error:'Query failed'},{status:503});
  const ids=(fields||[]).map(field=>field.id);
  const {data:values,error:valueError}=ids.length?await db.from('grouping_values').select('id,field_id,name,status').in('field_id',ids).eq('status','active').order('name').limit(1000):{data:[],error:null};
  return valueError?Response.json({error:'Query failed'},{status:503}):Response.json({fields:fields||[],values:values||[]},{headers:{'Cache-Control':'private, no-store'}});
 }
 let query=db.from(table).select('*').order('name').order('id').limit(500);
 if(mapping[table]) {
  if(!z.uuid().safeParse(parent).success) return Response.json({rows:[]});
  if(profile.role==='agent'&&['categories','grouping_fields','balozi_areas'].includes(table)&&!agentMitaas.includes(parent||''))return Response.json({rows:[]});
  if(agent&&table==='grouping_values'){
   const {data:field}=await db.from('grouping_fields').select('mtaa_id').eq('id',parent!).maybeSingle();
   if(!field||(field.mtaa_id!==null&&!agentMitaas.includes(field.mtaa_id)))return Response.json({rows:[]});
  }
  if(table==='categories'||table==='grouping_fields') query=query.or(`mtaa_id.is.null,mtaa_id.eq.${parent}`);
  else query=query.eq(mapping[table]!,parent!);
 }
 if(['mitaa','balozi_areas','categories','grouping_fields','grouping_values'].includes(table)) query=query.eq('status','active');
 if(profile.role==='mtaa_admin'&&['regions','districts','wards','mitaa'].includes(table)){
  const path=await locationPath(db,profile.mtaa_id);
  const scoped={regions:path.region,districts:path.district,wards:path.ward,mitaa:path.mtaa};
  query=query.eq('id',scoped[table as keyof typeof scoped]);
 }
 if(agent&&['regions','districts','wards','mitaa'].includes(table)){
  const paths=await Promise.all(agentMitaas.map(id=>locationPath(db,id)));
  const ids=paths.map(path=>({regions:path.region,districts:path.district,wards:path.ward,mitaa:path.mtaa}[table as 'regions'|'districts'|'wards'|'mitaa'])).filter((id):id is string=>!!id);
  if(!ids.length)return Response.json({rows:[]});
  query=query.in('id',ids);
 }
 const {data,error}=await query;
 if(error) return Response.json({error:'Query failed'},{status:503});
 return Response.json({rows:data},{headers:{'Cache-Control':'private, no-store'}});
}
