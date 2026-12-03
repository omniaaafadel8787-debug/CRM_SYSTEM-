-- KEYORA CRM — إعداد قاعدة البيانات (مرة واحدة بس)
create extension if not exists pgcrypto;

create table if not exists codes(code text primary key, kind text not null, active boolean default true, owner_name text, owner_phone text, activated_at timestamptz);
insert into codes(code,kind) select 'MGR-'||g,'MGR' from generate_series(2026,2075) g on conflict do nothing;
insert into codes(code,kind) select 'SLS-'||g,'SLS' from generate_series(2026,2075) g on conflict do nothing;

create table if not exists members(code text primary key, space text not null references codes(code), name text, phone text, active boolean default true, created_at timestamptz default now());
create table if not exists sessions(token uuid primary key default gen_random_uuid(), code text not null, space text not null, role text not null, name text, phone text, created_at timestamptz default now(), last_seen timestamptz default now());
create table if not exists records(space text not null, coll text not null, id text not null, owner_code text not null, data jsonb not null, deleted boolean default false, updated_at timestamptz default clock_timestamp(), primary key(space,coll,id));
create index if not exists records_sync on records(space,updated_at);
create table if not exists messages(id uuid primary key default gen_random_uuid(), space text not null, from_code text not null, from_name text, to_code text, body text, file_url text, file_name text, created_at timestamptz default clock_timestamp());
create index if not exists messages_sync on messages(space,created_at);

alter table codes enable row level security;
alter table members enable row level security;
alter table sessions enable row level security;
alter table records enable row level security;
alter table messages enable row level security;

create or replace function kc_digits(p text) returns text language sql immutable as $$ select right(regexp_replace(coalesce(p,''),'\D','','g'),10) $$;

-- تسجيل الدخول: الكود بيتربط بأول رقم تليفون يدخل بيه
create or replace function kc_login(p_code text, p_name text, p_phone text) returns json
language plpgsql security definer set search_path=public as $$
declare c text:=upper(regexp_replace(coalesce(p_code,''),'\s','','g')); r codes; m members; v_role text; v_space text; t uuid;
begin
  if c ~ '^(MGR|SLS)-\d{4}$' then
    select * into r from codes where code=c;
    if not found or not r.active then raise exception 'invalid_code'; end if;
    if r.owner_phone is not null and kc_digits(r.owner_phone)<>kc_digits(p_phone) then raise exception 'code_used'; end if;
    if r.owner_phone is null then update codes set owner_name=p_name, owner_phone=p_phone, activated_at=now() where code=c; end if;
    v_role:=case when r.kind='MGR' then 'manager' else 'solo' end; v_space:=c;
  elsif c ~ '^MGR-\d{4}-\d{2}$' then
    select * into m from members where code=c;
    if not found or not m.active then raise exception 'invalid_code'; end if;
    if not exists(select 1 from codes where code=m.space and active) then raise exception 'invalid_code'; end if;
    if m.phone is not null and m.phone<>'' and kc_digits(m.phone)<>kc_digits(p_phone) then raise exception 'code_used'; end if;
    v_role:='member'; v_space:=m.space;
  else raise exception 'invalid_code'; end if;
  insert into sessions(code,space,role,name,phone) values(c,v_space,v_role,p_name,p_phone) returning token into t;
  return json_build_object('token',t,'role',v_role,'space',v_space,'code',c);
end $$;

create or replace function kc_sess(p_token uuid) returns sessions
language plpgsql security definer set search_path=public as $$
declare s sessions;
begin
  select * into s from sessions where token=p_token;
  if not found then raise exception 'no_session'; end if;
  if not exists(select 1 from codes where code=s.space and active) then raise exception 'code_stopped'; end if;
  if s.role='member' and not exists(select 1 from members where code=s.code and active) then raise exception 'code_stopped'; end if;
  update sessions set last_seen=now() where token=p_token;
  return s;
end $$;

-- سحب البيانات: المدير يشوف شغل الفريق كله، السيلز يشوف اللي رفعه بس
create or replace function kc_pull(p_token uuid, p_since timestamptz) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token);
begin
  return json_build_object('now',clock_timestamp(),'rows',coalesce((select json_agg(json_build_object('coll',coll,'id',id,'data',data,'deleted',deleted,'owner',owner_code))
    from records where space=s.space and updated_at>coalesce(p_since,'epoch') and (s.role<>'member' or owner_code=s.code)),'[]'::json));
end $$;

create or replace function kc_push(p_token uuid, p_rows json) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token); x json;
begin
  for x in select * from json_array_elements(p_rows) loop
    insert into records(space,coll,id,owner_code,data,deleted,updated_at)
    values(s.space,x->>'coll',x->>'id',s.code,x->'data',coalesce((x->>'deleted')::boolean,false),clock_timestamp())
    on conflict(space,coll,id) do update set data=excluded.data, deleted=excluded.deleted, updated_at=clock_timestamp()
    where records.owner_code=s.code or s.role='manager';
  end loop;
  return json_build_object('now',clock_timestamp());
end $$;

-- الفريق
create or replace function kc_team(p_token uuid) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token);
begin
  return json_build_object('manager',(select json_build_object('code',code,'name',owner_name) from codes where code=s.space),
    'members',coalesce((select json_agg(json_build_object('code',code,'name',name,'phone',case when s.role='manager' then phone end,'active',active) order by code) from members where space=s.space),'[]'::json));
end $$;

create or replace function kc_add_member(p_token uuid, p_name text, p_phone text) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token); n int; c text;
begin
  if s.role<>'manager' then raise exception 'not_manager'; end if;
  select coalesce(max(right(code,2)::int),0)+1 into n from members where space=s.space;
  if n>99 then raise exception 'team_full'; end if;
  c:=s.space||'-'||lpad(n::text,2,'0');
  insert into members(code,space,name,phone) values(c,s.space,p_name,p_phone);
  return json_build_object('code',c);
end $$;

create or replace function kc_set_member(p_token uuid, p_code text, p_active boolean) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token);
begin
  if s.role<>'manager' then raise exception 'not_manager'; end if;
  update members set active=p_active where code=p_code and space=s.space;
  return json_build_object('ok',true);
end $$;

-- الشات: عام للفريق كله أو خاص بين شخصين
create or replace function kc_send(p_token uuid, p_to text, p_body text, p_file_url text, p_file_name text) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token);
begin
  insert into messages(space,from_code,from_name,to_code,body,file_url,file_name) values(s.space,s.code,s.name,nullif(p_to,''),p_body,p_file_url,p_file_name);
  return json_build_object('ok',true);
end $$;

create or replace function kc_chat(p_token uuid, p_since timestamptz) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token);
begin
  return json_build_object('now',clock_timestamp(),'rows',coalesce((select json_agg(m order by created_at) from messages m
    where space=s.space and created_at>coalesce(p_since,'epoch') and (to_code is null or to_code=s.code or from_code=s.code)),'[]'::json));
end $$;

grant execute on function kc_login(text,text,text), kc_pull(uuid,timestamptz), kc_push(uuid,json), kc_team(uuid), kc_add_member(uuid,text,text), kc_set_member(uuid,text,boolean), kc_send(uuid,text,text,text,text), kc_chat(uuid,timestamptz) to anon;
revoke execute on function kc_sess(uuid) from anon, public;

-- مكان صور وملفات الشات (حد أقصى 10 ميجا للملف)
insert into storage.buckets(id,name,public,file_size_limit) values('chat_attachments','chat_attachments',true,10485760) on conflict(id) do nothing;
drop policy if exists "kc upload" on storage.objects;
create policy "kc upload" on storage.objects for insert to anon with check (bucket_id='chat_attachments');
