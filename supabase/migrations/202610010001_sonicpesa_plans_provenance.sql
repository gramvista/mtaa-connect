-- Add the requested term pricing, SonicPesa reconciliation, and registration provenance.
alter table public.payments add column if not exists term_months smallint not null default 6;
alter table public.subscriptions add column if not exists term_months smallint not null default 6;
alter table public.payments drop constraint if exists payments_amount_check;
alter table public.subscriptions drop constraint if exists subscriptions_amount_check;
update public.payments set term_months=case amount when 500 then 1 when 1000 then 2 when 1500 then 3 when 3000 then 6 when 6000 then 12 else 6 end;
update public.subscriptions set term_months=case amount when 500 then 1 when 1000 then 2 when 1500 then 3 when 3000 then 6 when 6000 then 12 else 6 end;
alter table public.payments add constraint payments_plan_check check ((term_months,amount) in ((1,500),(2,1000),(3,1500),(6,3000),(12,6000)));
alter table public.subscriptions add constraint subscriptions_plan_check check ((term_months,amount) in ((1,500),(2,1000),(3,1500),(6,3000),(12,6000)));
alter table public.agent_commissions drop constraint if exists agent_commissions_amount_check;
alter table public.agent_commissions add constraint agent_commissions_amount_check check(amount in (50,100,150,300,600));

-- The SonicPesa order ID is provider generated; replace the local attempt ID once
-- the create_order response arrives so callbacks map to the correct payment.
alter table private.payment_attempts drop constraint if exists payment_attempts_order_reference_check;
alter table private.payment_attempts add constraint payment_attempts_order_reference_check check (length(order_reference) between 1 and 120);
create or replace function public.prepare_payment_attempt(p_payment uuid,p_provider text) returns text
language plpgsql security definer set search_path='' as $$
declare p public.payments; previous private.payment_attempts; next_number integer; order_ref text;
begin
 select * into p from public.payments where id=p_payment for update;
 if p.id is null or p.provider<>p_provider or p.status<>'pending' or p_provider not in ('clickpesa','sonicpesa') then raise exception 'Invalid payment attempt'; end if;
 select * into previous from private.payment_attempts where payment_id=p_payment and provider=p_provider order by attempt_number desc limit 1;
 if found and previous.status in ('created','processing','successful') then return previous.order_reference; end if;
 next_number:=coalesce(previous.attempt_number,0)+1;
 if next_number>99 then raise exception 'Payment retry limit reached'; end if;
 order_ref:=case when p_provider='clickpesa' then 'MC'||upper(substr(replace(p_payment::text,'-',''),1,16))||lpad(next_number::text,2,'0') else 'MCSP'||upper(replace(p_payment::text,'-',''))||lpad(next_number::text,2,'0') end;
 insert into private.payment_attempts(payment_id,provider,attempt_number,order_reference) values(p_payment,p_provider,next_number,order_ref);
 return order_ref;
end $$;
create or replace function public.record_payment_attempt(p_payment uuid,p_provider text,p_order_reference text,p_transaction_id text,p_status text) returns void
language plpgsql security definer set search_path='' as $$
begin
 if p_provider not in ('clickpesa','sonicpesa') or p_status not in ('processing','failed','successful') or length(p_order_reference) not between 1 and 120 or
   (p_transaction_id is not null and length(p_transaction_id) not between 1 and 200) then raise exception 'Invalid payment attempt update'; end if;
 update private.payment_attempts a set provider_transaction_id=coalesce(a.provider_transaction_id,p_transaction_id),
 status=case when a.status='successful' then 'successful' else p_status end,updated_at=now()
 from public.payments p where a.payment_id=p_payment and a.provider=p_provider and a.order_reference=p_order_reference
 and p.id=a.payment_id and p.provider=a.provider and (a.provider_transaction_id is null or p_transaction_id is null or a.provider_transaction_id=p_transaction_id);
 if not found then raise exception 'Payment attempt not found'; end if;
end $$;
create or replace function public.payment_for_order_reference(p_provider text,p_order_reference text) returns uuid
language plpgsql stable security definer set search_path='' as $$
declare result uuid;
begin
 if p_provider not in ('clickpesa','sonicpesa') then raise exception 'Payment attempt not found'; end if;
 select payment_id into result from private.payment_attempts where provider=p_provider and order_reference=p_order_reference;
 if result is null then raise exception 'Payment attempt not found'; end if; return result;
end $$;
create or replace function public.latest_payment_attempt(p_payment uuid,p_provider text) returns text
language plpgsql stable security definer set search_path='' as $$
declare result text;
begin
 if p_provider not in ('clickpesa','sonicpesa') then raise exception 'Payment attempt not found'; end if;
 select order_reference into result from private.payment_attempts where payment_id=p_payment and provider=p_provider order by attempt_number desc limit 1;
 return result;
end $$;
create function public.map_payment_attempt(p_payment uuid,p_provider text,p_old_reference text,p_new_reference text) returns void
language plpgsql security definer set search_path='' as $$
begin
 if p_provider<>'sonicpesa' or length(p_new_reference) not between 1 and 120 then raise exception 'Invalid SonicPesa order mapping'; end if;
 update private.payment_attempts set order_reference=p_new_reference,updated_at=now()
 where payment_id=p_payment and provider=p_provider and order_reference=p_old_reference and status='created';
 if not found then raise exception 'SonicPesa attempt not found'; end if;
end $$;
revoke all on function public.map_payment_attempt(uuid,text,text,text) from public,anon,authenticated;
grant execute on function public.map_payment_attempt(uuid,text,text,text) to service_role;

drop function public.create_payment(uuid,uuid,text,uuid);
create function public.create_payment(p_actor uuid,p_resident uuid,p_provider text,p_key uuid,p_months integer default 6) returns uuid
language plpgsql security definer set search_path='' as $$
declare tenant uuid; pid uuid; old_payment public.payments; fee integer;
begin
 select mtaa_id into tenant from public.residents where id=p_resident;
 if tenant is null then raise exception 'Resident not found'; end if;
 perform private.require_actor(p_actor,tenant);
 fee:=case p_months when 1 then 500 when 2 then 1000 when 3 then 1500 when 6 then 3000 when 12 then 6000 else null end;
 if fee is null or p_provider not in ('mock','pending','clickpesa','sonicpesa') then raise exception 'Invalid payment plan'; end if;
 insert into public.payments(resident_id,mtaa_id,provider,idempotency_key,amount,term_months) values(p_resident,tenant,p_provider,p_key,fee,p_months)
 on conflict(idempotency_key) do nothing returning id into pid;
 if pid is null then
  select * into old_payment from public.payments where idempotency_key=p_key;
  if old_payment.resident_id<>p_resident or old_payment.provider<>p_provider or old_payment.term_months<>p_months then raise exception 'Idempotency key conflict'; end if;
  return old_payment.id;
 end if;
 insert into public.audit_logs(actor_id,action,entity_type,entity_id,mtaa_id) values(p_actor,'payment.created','payment',pid,tenant);
 return pid;
end $$;
revoke all on function public.create_payment(uuid,uuid,text,uuid,integer) from public,anon,authenticated;
grant execute on function public.create_payment(uuid,uuid,text,uuid,integer) to service_role;

drop function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text,uuid[],text[],text);
create function public.register_public_resident(p_token text,p_request text,p_mtaa uuid,p_balozi uuid,p_name text,p_phone text,p_categories uuid[],p_consent boolean,p_provider text,p_groups uuid[],p_occupations text[],p_occupation_other text,p_months integer)
returns uuid language plpgsql security definer set search_path='' as $$
declare old_session private.registration_sessions; rid uuid; pid uuid; groups uuid[]; fee integer;
begin
 if p_token is null or p_token !~ '^[a-f0-9]{64}$' or p_request is null or p_request !~ '^[a-f0-9]{64}$' then raise exception 'Invalid session'; end if;
 perform pg_advisory_xact_lock(hashtextextended(p_token,0)); select * into old_session from private.registration_sessions where token_hash=p_token;
 if found then if old_session.expires_at<=now() or old_session.request_hash<>p_request then raise exception 'Session conflict'; end if; return old_session.payment_id; end if;
 fee:=case p_months when 1 then 500 when 2 then 1000 when 3 then 1500 when 6 then 3000 when 12 then 6000 else null end;
 if p_consent is distinct from true or fee is null or p_provider not in ('pending','mock','clickpesa','sonicpesa') then raise exception 'Invalid registration'; end if;
 if coalesce(cardinality(p_categories),0) not between 1 and 2 then raise exception 'Select one or two categories'; end if;
 if not exists(select 1 from public.mitaa where id=p_mtaa and status='active') then raise exception 'Invalid Mtaa'; end if;
 if p_balozi is not null and not exists(select 1 from public.balozi_areas b where b.id=p_balozi and b.mtaa_id=p_mtaa and b.status='active') then raise exception 'Invalid area'; end if;
 groups:=coalesce((select array_agg(distinct g) from unnest(p_groups) g),'{}'::uuid[]);
 if (select count(distinct v.field_id) from public.grouping_values v where v.id=any(groups))<>cardinality(groups) then raise exception 'One value per grouping field'; end if;
 if exists(select 1 from unnest(groups) g where not exists(select 1 from public.grouping_values v join public.grouping_fields f on f.id=v.field_id where v.id=g and v.status='active' and f.status='active' and (f.mtaa_id is null or f.mtaa_id=p_mtaa))) then raise exception 'Invalid group value'; end if;
 insert into public.residents(mtaa_id,balozi_area_id,full_name,phone_number,consent_at,consent_version,registration_status)
 values(p_mtaa,p_balozi,trim(p_name),p_phone,now(),'2026-10-public-v1','pending') returning id into rid;
 insert into public.resident_categories(resident_id,category_id) select rid,unnest(p_categories);
 if cardinality(groups)>0 then insert into public.resident_groups(resident_id,value_id,field_id) select rid,v.id,v.field_id from public.grouping_values v where v.id=any(groups); end if;
 perform private.replace_resident_occupations(rid,p_occupations,p_occupation_other);
 insert into public.payments(resident_id,mtaa_id,provider,idempotency_key,amount,term_months,currency) values(rid,p_mtaa,p_provider,gen_random_uuid(),fee,p_months,'TZS') returning id into pid;
 insert into private.registration_sessions(token_hash,request_hash,resident_id,payment_id) values(p_token,p_request,rid,pid);
 insert into public.audit_logs(action,entity_type,entity_id,mtaa_id,metadata) values('resident.self_registered','resident',rid,p_mtaa,jsonb_build_object('payment_id',pid,'consent_version','2026-10-public-v1'));
 return pid;
end $$;
revoke all on function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text,uuid[],text[],text,integer) from public,anon,authenticated;
grant execute on function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text,uuid[],text[],text,integer) to service_role;
-- Keep the prior RPC arity available for existing server integrations. Legacy
-- calls continue to select the former six-month option.
create function public.register_public_resident(p_token text,p_request text,p_mtaa uuid,p_balozi uuid,p_name text,p_phone text,p_categories uuid[],p_consent boolean,p_provider text,p_groups uuid[],p_occupations text[],p_occupation_other text)
returns uuid language sql security definer set search_path='' as $$
 select public.register_public_resident(p_token,p_request,p_mtaa,p_balozi,p_name,p_phone,p_categories,p_consent,p_provider,p_groups,p_occupations,p_occupation_other,6)
$$;
revoke all on function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text,uuid[],text[],text) from public,anon,authenticated;
grant execute on function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text,uuid[],text[],text) to service_role;
create function public.register_public_resident(p_token text,p_request text,p_mtaa uuid,p_balozi uuid,p_name text,p_phone text,p_categories uuid[],p_consent boolean,p_provider text)
returns uuid language sql security definer set search_path='' as $$
 select public.register_public_resident(p_token,p_request,p_mtaa,p_balozi,p_name,p_phone,p_categories,p_consent,p_provider,'{}'::uuid[],null::text[],null::text,6)
$$;
revoke all on function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text) from public,anon,authenticated;
grant execute on function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text) to service_role;
create function public.register_public_resident(p_token text,p_request text,p_mtaa uuid,p_balozi uuid,p_name text,p_phone text,p_categories uuid[],p_consent boolean,p_provider text,p_groups uuid[])
returns uuid language sql security definer set search_path='' as $$
 select public.register_public_resident(p_token,p_request,p_mtaa,p_balozi,p_name,p_phone,p_categories,p_consent,p_provider,p_groups,null::text[],null::text,6)
$$;
revoke all on function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text,uuid[]) from public,anon,authenticated;
grant execute on function public.register_public_resident(text,text,uuid,uuid,text,text,uuid[],boolean,text,uuid[]) to service_role;

drop function public.register_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,text,uuid,uuid[],text[],text);
create function public.register_agent_resident(p_actor uuid,p_mtaa uuid,p_balozi uuid,p_name text,p_phone text,p_categories uuid[],p_consent boolean,p_provider text,p_key uuid,p_groups uuid[],p_occupations text[],p_occupation_other text,p_months integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare rid uuid; pid uuid; groups uuid[]; old_payment public.payments; fee integer;
begin
 perform private.require_agent(p_actor,p_mtaa);
 select * into old_payment from public.payments where idempotency_key=p_key;
 if found then if old_payment.agent_id<>p_actor or old_payment.mtaa_id<>p_mtaa or old_payment.provider<>p_provider or old_payment.term_months<>p_months then raise exception 'Idempotency conflict'; end if; return jsonb_build_object('resident_id',old_payment.resident_id,'payment_id',old_payment.id); end if;
 fee:=case p_months when 1 then 500 when 2 then 1000 when 3 then 1500 when 6 then 3000 when 12 then 6000 else null end;
 if p_consent is distinct from true or fee is null or p_provider not in ('pending','mock','clickpesa','sonicpesa') then raise exception 'Invalid registration'; end if;
 if coalesce(cardinality(p_categories),0) not between 1 and 2 then raise exception 'Select one or two categories'; end if;
 if p_balozi is not null and not exists(select 1 from public.balozi_areas where id=p_balozi and mtaa_id=p_mtaa and status='active') then raise exception 'Invalid Balozi'; end if;
 groups:=coalesce((select array_agg(distinct g) from unnest(p_groups) g),'{}'::uuid[]);
 if (select count(distinct v.field_id) from public.grouping_values v where v.id=any(groups))<>cardinality(groups) then raise exception 'One value per grouping field'; end if;
 if exists(select 1 from unnest(groups) g where not exists(select 1 from public.grouping_values v join public.grouping_fields f on f.id=v.field_id where v.id=g and v.status='active' and f.status='active' and (f.mtaa_id is null or f.mtaa_id=p_mtaa))) then raise exception 'Invalid group value'; end if;
 insert into public.residents(mtaa_id,balozi_area_id,full_name,phone_number,consent_at,consent_version,created_by,registration_status)
 values(p_mtaa,p_balozi,trim(p_name),p_phone,now(),'2026-10-agent-v1',p_actor,'pending') returning id into rid;
 insert into public.resident_categories(resident_id,category_id) select rid,unnest(p_categories);
 if cardinality(groups)>0 then insert into public.resident_groups(resident_id,value_id,field_id) select rid,v.id,v.field_id from public.grouping_values v where v.id=any(groups); end if;
 perform private.replace_resident_occupations(rid,p_occupations,p_occupation_other);
 insert into public.payments(resident_id,mtaa_id,provider,idempotency_key,agent_id,amount,term_months) values(rid,p_mtaa,p_provider,p_key,p_actor,fee,p_months) returning id into pid;
 insert into public.audit_logs(actor_id,action,entity_type,entity_id,mtaa_id,metadata) values(p_actor,'agent.registration','resident',rid,p_mtaa,jsonb_build_object('payment_id',pid));
 return jsonb_build_object('resident_id',rid,'payment_id',pid);
end $$;
revoke all on function public.register_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,text,uuid,uuid[],text[],text,integer) from public,anon,authenticated;
grant execute on function public.register_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,text,uuid,uuid[],text[],text,integer) to service_role;
create function public.register_agent_resident(p_actor uuid,p_mtaa uuid,p_balozi uuid,p_name text,p_phone text,p_categories uuid[],p_consent boolean,p_provider text,p_key uuid,p_groups uuid[],p_occupations text[],p_occupation_other text)
returns jsonb language sql security definer set search_path='' as $$
 select public.register_agent_resident(p_actor,p_mtaa,p_balozi,p_name,p_phone,p_categories,p_consent,p_provider,p_key,p_groups,p_occupations,p_occupation_other,6)
$$;
revoke all on function public.register_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,text,uuid,uuid[],text[],text) from public,anon,authenticated;
grant execute on function public.register_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,text,uuid,uuid[],text[],text) to service_role;
create function public.register_agent_resident(p_actor uuid,p_mtaa uuid,p_balozi uuid,p_name text,p_phone text,p_categories uuid[],p_consent boolean,p_provider text,p_key uuid)
returns jsonb language sql security definer set search_path='' as $$
 select public.register_agent_resident(p_actor,p_mtaa,p_balozi,p_name,p_phone,p_categories,p_consent,p_provider,p_key,'{}'::uuid[],null::text[],null::text,6)
$$;
revoke all on function public.register_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,text,uuid) from public,anon,authenticated;
grant execute on function public.register_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,text,uuid) to service_role;

create or replace function public.settle_payment(p_payment uuid,p_provider text,p_reference text,p_event text,p_amount integer,p_currency text)
returns uuid language plpgsql security definer set search_path='' as $$
declare p public.payments; sid uuid; start_time timestamptz; event_payment uuid;
begin
 select * into p from public.payments where id=p_payment for update;
 if p.id is null or p.provider<>p_provider or p_amount<>p.amount or p_currency<>'TZS' or length(p_reference)<1 or length(p_event)<1 then raise exception 'Invalid verified payment'; end if;
 insert into private.webhook_events(provider,event_id,payment_id) values(p_provider,p_event,p_payment) on conflict do nothing;
 select payment_id into event_payment from private.webhook_events where provider=p_provider and event_id=p_event;
 if event_payment<>p_payment then raise exception 'Event conflict'; end if;
 if p.status='successful' then if p.provider_reference<>p_reference then raise exception 'Reference conflict'; end if; return p.subscription_id; end if;
 if p.status<>'pending' then raise exception 'Payment is not pending'; end if;
 perform 1 from public.residents where id=p.resident_id for update;
 select greatest(now(),coalesce(max(expires_at),now())) into start_time from public.subscriptions where resident_id=p.resident_id and status='active';
 insert into public.subscriptions(resident_id,mtaa_id,amount,term_months,starts_at,expires_at)
 values(p.resident_id,p.mtaa_id,p.amount,p.term_months,start_time,(start_time at time zone 'Africa/Dar_es_Salaam' + make_interval(months=>p.term_months)) at time zone 'Africa/Dar_es_Salaam') returning id into sid;
 update public.payments set status='successful',provider_reference=p_reference,subscription_id=sid,paid_at=now() where id=p.id;
 if p.agent_id is not null then
  insert into public.agent_commissions(agent_id,resident_id,payment_id,mtaa_id,amount)
  values(p.agent_id,p.resident_id,p.id,p.mtaa_id,p.amount/10) on conflict(payment_id) do nothing;
 end if;
 perform private.queue_welcome(p.resident_id);
 insert into public.audit_logs(action,entity_type,entity_id,mtaa_id,metadata) values('payment.verified','payment',p.id,p.mtaa_id,jsonb_build_object('subscription_id',sid,'provider',p_provider));
 return sid;
end $$;

-- A missing Balozi assignment must not prevent otherwise eligible residents
-- from receiving welcome messages or Mtaa-wide messages.
create or replace function private.eligible(rid uuid) returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.residents r join public.mitaa m on m.id=r.mtaa_id left join public.balozi_areas b on b.id=r.balozi_area_id
 where r.id=rid and r.status='active' and r.registration_status='approved' and m.status='active'
 and (r.balozi_area_id is null or b.status='active')
 and exists(select 1 from public.subscriptions s where s.resident_id=r.id and s.status='active' and s.starts_at<=now() and s.expires_at>now()))
$$;
-- A registration receives its welcome SMS immediately after the resident and
-- message consent have been saved. Subscription and residence approval still
-- gate every other campaign.
create or replace function private.queue_welcome(rid uuid) returns void language plpgsql security definer set search_path='' as $$
declare r public.residents; cid uuid; body text;
begin
 select * into r from public.residents where id=rid and status='active' and consent_at is not null;
 if r.id is null then return; end if;
 select replace(replace(t.message,'{{name}}',split_part(trim(r.full_name),' ',1)),'{{mtaa}}',m.name)
 into body from public.sms_templates t cross join public.mitaa m where t.name='welcome' and m.id=r.mtaa_id;
 insert into public.sms_campaigns(mtaa_id,title,message,target_type,status,total_recipients,welcome_resident_id,confirmed_at,units_per_message)
 values(r.mtaa_id,'Karibu Mtaa Connect',body,'welcome','queued',1,rid,now(),private.sms_units(body))
 on conflict(welcome_resident_id) do nothing returning id into cid;
 if cid is not null then insert into public.sms_recipients(campaign_id,resident_id,mtaa_id,phone_number_snapshot) values(cid,rid,r.mtaa_id,r.phone_number); end if;
end $$;
create or replace function private.after_resident_created() returns trigger language plpgsql security definer set search_path='' as $$
begin perform private.queue_welcome(new.id); return new; end $$;
do $$ declare rid uuid; begin
 for rid in select id from public.residents where status='active' and consent_at is not null loop
  perform private.queue_welcome(rid);
 end loop;
end $$;
drop trigger if exists welcome_after_resident_created on public.residents;
create trigger welcome_after_resident_created after insert on public.residents for each row execute function private.after_resident_created();
create or replace function public.claim_sms(p_limit integer default 50)
returns table(id uuid,phone text,message text,mtaa_id uuid) language plpgsql security definer set search_path='' as $$
begin
 if p_limit not between 1 and 100 then raise exception 'Invalid batch size'; end if;
 update public.sms_recipients set status='uncertain',error_message='Worker lease expired; reconcile with provider before retry' where status='processing' and claimed_at<now()-interval '10 minutes';
 update public.sms_recipients s set status='cancelled' where status='pending'
 and exists(select 1 from public.sms_campaigns c where c.id=s.campaign_id and c.status in ('queued','processing') and c.target_type<>'welcome')
 and not private.eligible(s.resident_id);
 return query with picked as (
  select s.id from public.sms_recipients s join public.sms_campaigns c on c.id=s.campaign_id
  join public.residents r on r.id=s.resident_id
  where s.status='pending' and c.status in ('queued','processing')
  and ((c.target_type='welcome' and r.status='active' and r.consent_at is not null) or (c.target_type<>'welcome' and private.eligible(s.resident_id)))
  order by c.created_at,s.id for update of s skip locked limit p_limit
 ), claimed as (
  update public.sms_recipients s set status='processing',claimed_at=now(),attempts=attempts+1 from picked where s.id=picked.id
  returning s.id,s.phone_number_snapshot,s.campaign_id,s.resident_id,s.mtaa_id
 )
 select claimed.id,claimed.phone_number_snapshot,
  case when c.target_type='welcome' then c.message else 'Habari '||split_part(trim(r.full_name),' ',1)||' wa mtaa '||m.name||', '||c.message end,
  claimed.mtaa_id from claimed join public.sms_campaigns c on c.id=claimed.campaign_id join public.residents r on r.id=claimed.resident_id join public.mitaa m on m.id=claimed.mtaa_id;
end $$;
revoke all on function public.claim_sms(integer) from public,anon,authenticated;
grant execute on function public.claim_sms(integer) to service_role;
create or replace function public.public_registration_receipt(p_token text) returns jsonb
language sql stable security definer set search_path='' as $$
 select jsonb_build_object('payment_id',p.id,'resident_id',r.id,'phone',r.phone_number,'provider',p.provider,
 'idempotency_key',p.idempotency_key,'payment_status',p.status,'registration_status',r.registration_status,'mtaa',m.name,
 'amount',p.amount,'months',p.term_months,'currency',p.currency,'expires_at',sub.expires_at)
 from private.registration_sessions s join public.residents r on r.id=s.resident_id join public.payments p on p.id=s.payment_id
 join public.mitaa m on m.id=r.mtaa_id left join public.subscriptions sub on sub.id=p.subscription_id
 where s.token_hash=p_token and s.expires_at>now()
$$;
revoke all on function public.public_registration_receipt(text) from public,anon,authenticated;
grant execute on function public.public_registration_receipt(text) to service_role;
create function private.resident_registration_source(p_resident uuid) returns text
language sql stable security definer set search_path='' as $$
 select case when r.created_by is null then 'self' when p.role='agent' then 'agent' when p.role='super_admin' then 'super_admin' else 'administrator' end
 from public.residents r left join public.profiles p on p.id=r.created_by
 where r.id=p_resident and (current_setting('request.jwt.claim.role',true)='service_role' or private.is_mtaa_admin(r.mtaa_id) or exists(select 1 from public.profiles me where me.id=auth.uid() and me.role='super_admin' and me.status='active'))
$$;
create function private.resident_registrar_name(p_resident uuid) returns text
language sql stable security definer set search_path='' as $$
 select coalesce(p.full_name,case when r.created_by is null then 'Mwenyewe' else 'Akaunti imefungwa' end)
 from public.residents r left join public.profiles p on p.id=r.created_by
 where r.id=p_resident and (current_setting('request.jwt.claim.role',true)='service_role' or private.is_mtaa_admin(r.mtaa_id) or exists(select 1 from public.profiles me where me.id=auth.uid() and me.role='super_admin' and me.status='active'))
$$;
revoke all on function private.resident_registration_source(uuid),private.resident_registrar_name(uuid) from public,anon;
grant execute on function private.resident_registration_source(uuid),private.resident_registrar_name(uuid) to authenticated,service_role;

create or replace view public.resident_directory with(security_invoker=true) as
select r.*,coalesce(b.name,'') as balozi_name,m.name as mtaa_name,
 coalesce((select array_agg(rc.category_id) from public.resident_categories rc where rc.resident_id=r.id),'{}'::uuid[]) category_ids,
 coalesce((select string_agg(c.name,', ' order by c.name) from public.resident_categories rc join public.categories c on c.id=rc.category_id where rc.resident_id=r.id),'') category_names,
 (select max(s.expires_at) from public.subscriptions s where s.resident_id=r.id and s.status in ('active','expired')) expires_at,
 case when exists(select 1 from public.subscriptions s where s.resident_id=r.id and s.status='active' and s.starts_at<=now() and s.expires_at>now()) then 'active' when exists(select 1 from public.subscriptions s where s.resident_id=r.id and s.status in ('active','expired') and s.expires_at<=now()) then 'expired' else 'pending' end subscription_status,
 coalesce((select array_agg(rg.value_id) from public.resident_groups rg where rg.resident_id=r.id),'{}'::uuid[]) group_value_ids,
 coalesce((select string_agg(f.name||': '||v.name,', ' order by f.name) from public.resident_groups rg join public.grouping_values v on v.id=rg.value_id join public.grouping_fields f on f.id=rg.field_id where rg.resident_id=r.id),'') group_names,
 coalesce(b.name,'') as balozi_area_name,coalesce(b.balozi_name,'') as balozi_leader_name,w.name as ward_name,d.name as district_name,region.name as region_name,
 coalesce((select array_agg(ro.occupation_code order by o.sort_order) from public.resident_occupations ro join public.occupations o on o.code=ro.occupation_code where ro.resident_id=r.id),'{}'::text[]) occupation_codes,
 coalesce((select string_agg(case when ro.detail is null then o.name else o.name||': '||ro.detail end,', ' order by o.sort_order) from public.resident_occupations ro join public.occupations o on o.code=ro.occupation_code where ro.resident_id=r.id),'') occupation_names,
 coalesce((select max(ro.detail) from public.resident_occupations ro where ro.resident_id=r.id and ro.occupation_code='nyingine'),'') occupation_other,
 private.resident_registration_source(r.id) as registered_where,
 private.resident_registrar_name(r.id) as registered_by_name
from public.residents r left join public.balozi_areas b on b.id=r.balozi_area_id
join public.mitaa m on m.id=r.mtaa_id join public.wards w on w.id=m.ward_id join public.districts d on d.id=w.district_id join public.regions region on region.id=d.region_id;
grant select on public.resident_directory to authenticated,service_role;

create function public.save_agent_resident(p_actor uuid,p_mtaa uuid,p_balozi uuid,p_name text,p_phone text,p_categories uuid[],p_consent boolean,p_id uuid,p_groups uuid[],p_occupations text[],p_occupation_other text)
returns uuid language plpgsql security definer set search_path='' as $$
declare r public.residents; groups uuid[];
begin
 perform private.require_agent(p_actor,p_mtaa);
 select * into r from public.residents where id=p_id and mtaa_id=p_mtaa and created_by=p_actor for update;
 if r.id is null then raise exception 'Resident not found'; end if;
 if p_consent is distinct from true or coalesce(cardinality(p_categories),0) not between 1 and 2 then raise exception 'Invalid resident details'; end if;
 if p_balozi is not null and not exists(select 1 from public.balozi_areas where id=p_balozi and mtaa_id=p_mtaa and status='active') then raise exception 'Invalid Balozi'; end if;
 groups:=coalesce((select array_agg(distinct g) from unnest(p_groups) g),'{}'::uuid[]);
 if (select count(distinct v.field_id) from public.grouping_values v where v.id=any(groups))<>cardinality(groups) then raise exception 'One value per grouping field'; end if;
 if exists(select 1 from unnest(groups) g where not exists(select 1 from public.grouping_values v join public.grouping_fields f on f.id=v.field_id where v.id=g and v.status='active' and f.status='active' and (f.mtaa_id is null or f.mtaa_id=p_mtaa))) then raise exception 'Invalid group value'; end if;
 update public.residents set balozi_area_id=p_balozi,full_name=trim(p_name),phone_number=p_phone where id=p_id;
 delete from public.resident_categories where resident_id=p_id;
 insert into public.resident_categories(resident_id,category_id) select p_id,unnest(p_categories);
 delete from public.resident_groups where resident_id=p_id;
 if cardinality(groups)>0 then insert into public.resident_groups(resident_id,value_id,field_id) select p_id,v.id,v.field_id from public.grouping_values v where v.id=any(groups); end if;
 perform private.replace_resident_occupations(p_id,p_occupations,p_occupation_other);
 insert into public.audit_logs(actor_id,action,entity_type,entity_id,mtaa_id) values(p_actor,'resident.updated_by_agent','resident',p_id,p_mtaa);
 return p_id;
end $$;
revoke all on function public.save_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,uuid,uuid[],text[],text) from public,anon,authenticated;
grant execute on function public.save_agent_resident(uuid,uuid,uuid,text,text,uuid[],boolean,uuid,uuid[],text[],text) to service_role;

create or replace function public.delete_resident_permanently(p_actor uuid,p_resident uuid) returns void
language plpgsql security definer set search_path='' as $$
declare r public.residents; actor public.profiles; affected_campaign uuid;
begin
 select * into actor from public.profiles where id=p_actor and status='active';
 if actor.id is null or actor.role not in ('super_admin','mtaa_admin','agent') then raise exception 'Forbidden'; end if;
 select * into r from public.residents where id=p_resident for update;
 if r.id is null then raise exception 'Resident not found'; end if;
 if actor.role='mtaa_admin' and actor.mtaa_id<>r.mtaa_id then raise exception 'Forbidden'; end if;
 if actor.role='agent' and (r.created_by<>actor.id or not exists(select 1 from public.agent_mtaa_assignments a where a.agent_id=actor.id and a.mtaa_id=r.mtaa_id and a.status='active')) then raise exception 'Forbidden'; end if;
 delete from private.registration_sessions where resident_id=p_resident;
 delete from public.agent_commissions where resident_id=p_resident;
 delete from private.webhook_events e using public.payments p where e.payment_id=p.id and p.resident_id=p_resident;
 delete from public.payments where resident_id=p_resident; delete from public.subscriptions where resident_id=p_resident;
 for affected_campaign in select distinct campaign_id from public.sms_recipients where resident_id=p_resident loop
  delete from public.sms_recipients where campaign_id=affected_campaign and resident_id=p_resident;
  if exists(select 1 from public.sms_campaigns where id=affected_campaign and welcome_resident_id=p_resident) then delete from public.sms_campaigns where id=affected_campaign;
  else update public.sms_campaigns c set total_recipients=(select count(*) from public.sms_recipients s where s.campaign_id=c.id) where c.id=affected_campaign; perform private.refresh_campaign(affected_campaign); end if;
 end loop;
 delete from public.sms_campaigns where welcome_resident_id=p_resident; delete from public.resident_categories where resident_id=p_resident;
 delete from public.resident_groups where resident_id=p_resident; delete from public.resident_occupations where resident_id=p_resident;
 delete from public.residents where id=p_resident;
 insert into public.audit_logs(actor_id,action,entity_type,entity_id,mtaa_id) values(p_actor,'resident.deleted_permanently','resident',p_resident,r.mtaa_id);
end $$;
revoke all on function public.delete_resident_permanently(uuid,uuid) from public,anon,authenticated;
grant execute on function public.delete_resident_permanently(uuid,uuid) to service_role;
