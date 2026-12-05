-- KEYORA CRM — تحديث 3: حفظ أوراق الشركات والعقود على السحابة
-- شغّليه مرة واحدة من SQL Editor (بعد keyora_v2.sql)

create table if not exists files(
  id text primary key,
  space text not null,
  owner_code text not null,
  name text,
  type text,
  size int,
  data bytea not null,
  created_at timestamptz default now()
);
create index if not exists files_space_idx on files(space);
alter table files enable row level security;   -- مفيش أي policies: الوصول بالدوال بس

-- رفع ملف (حد أقصى 8 MB للملف، و 50 MB لكل حساب)
create or replace function kc_file_put(p_token uuid, p_id text, p_name text, p_type text, p_b64 text) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token); b bytea; used bigint;
begin
  if p_id !~ '^doc_[A-Za-z0-9_]{4,40}$' then raise exception 'bad_file'; end if;
  b:=decode(p_b64,'base64');
  if length(b)>8*1024*1024 then raise exception 'file_too_big'; end if;
  select coalesce(sum(size),0) into used from files where space=s.space;
  if used+length(b)>50*1024*1024 then raise exception 'storage_full'; end if;
  insert into files(id,space,owner_code,name,type,size,data)
    values(p_id,s.space,s.code,left(coalesce(p_name,''),200),left(coalesce(p_type,''),100),length(b),b)
    on conflict(id) do nothing;
  return json_build_object('ok',true,'size',length(b));
end $$;

-- تحميل ملف
create or replace function kc_file_get(p_token uuid, p_id text) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token); f files;
begin
  select * into f from files where id=p_id and space=s.space;
  if not found or not kc_can_see(s,f.owner_code) then raise exception 'no_file'; end if;
  return json_build_object('name',f.name,'type',f.type,'b64',encode(f.data,'base64'));
end $$;

-- مسح ملف
create or replace function kc_file_del(p_token uuid, p_id text) returns json
language plpgsql security definer set search_path=public as $$
declare s sessions:=kc_sess(p_token);
begin
  delete from files where id=p_id and space=s.space and (owner_code=s.code or s.role<>'member' or kc_can_see(s,owner_code));
  return json_build_object('ok',true);
end $$;

grant execute on function kc_file_put(uuid,text,text,text,text), kc_file_get(uuid,text), kc_file_del(uuid,text) to anon;

-- أمان: الدوال الداخلية مش لازم تتنادى من برا
revoke execute on function kc_alive(text) from public, anon;
revoke execute on function kc_can_see(sessions,text) from public, anon;
