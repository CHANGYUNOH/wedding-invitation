-- Supabase 대시보드 > SQL Editor 에 붙여넣고 한 번 실행하세요. (여러 번 실행해도 안전합니다)
-- 하객(anon)은 RSVP를 제출만 할 수 있고, 조회·삭제는 대시보드(Table Editor)나 관리 화면(/admin, 비밀번호 필요)에서 합니다.
-- 방명록 비밀번호는 bcrypt 해시로만 저장되며 브라우저로 내려가지 않습니다.

create extension if not exists pgcrypto with schema extensions;

-- ---------- RSVP (참석 의사) ----------

create table if not exists public.rsvp (
  id          bigint generated always as identity primary key,
  side        text    not null check (side in ('groom', 'bride')),
  name        text    not null check (char_length(trim(name)) between 1 and 30),
  attending   boolean not null,
  headcount   int     not null default 1 check (headcount between 0 and 10),
  meal        text    not null check (meal in ('yes', 'no', 'undecided')),
  created_at  timestamptz not null default now()
);

alter table public.rsvp enable row level security;

drop policy if exists "guests can submit rsvp" on public.rsvp;
create policy "guests can submit rsvp" on public.rsvp
  for insert to anon, authenticated
  with check (true);

-- 제출(insert)만 허용한다. 조회·수정·삭제 권한은 주지 않는다.
revoke all on public.rsvp from anon, authenticated;
grant insert on public.rsvp to anon, authenticated;

-- ---------- 방명록 ----------

create table if not exists public.guestbook (
  id             bigint generated always as identity primary key,
  name           text not null check (char_length(name) between 1 and 20),
  message        text not null check (char_length(message) between 1 and 300),
  password_hash  text not null,
  created_at     timestamptz not null default now()
);

alter table public.guestbook enable row level security;

drop policy if exists "anyone can read guestbook" on public.guestbook;
create policy "anyone can read guestbook" on public.guestbook
  for select to anon, authenticated
  using (true);

-- password_hash 컬럼은 읽을 수 없도록 컬럼 단위로 권한을 준다.
revoke all on public.guestbook from anon, authenticated;
grant select (id, name, message, created_at) on public.guestbook to anon, authenticated;

-- 작성·삭제는 아래 함수로만 가능하다 (insert/delete 정책을 두지 않음).
create or replace function public.add_guestbook(p_name text, p_message text, p_password text)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  if p_password is null or char_length(p_password) not between 4 and 20 then
    raise exception '비밀번호는 4~20자로 입력해주세요.';
  end if;

  insert into public.guestbook (name, message, password_hash)
  values (trim(p_name), trim(p_message), crypt(p_password, gen_salt('bf')));
end;
$$;

create or replace function public.delete_guestbook(p_id bigint, p_password text)
returns boolean
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  deleted int;
begin
  delete from public.guestbook
  where id = p_id
    and password_hash = crypt(p_password, password_hash);
  get diagnostics deleted = row_count;
  return deleted > 0;
end;
$$;

revoke all on function public.add_guestbook(text, text, text) from public;
revoke all on function public.delete_guestbook(bigint, text) from public;
grant execute on function public.add_guestbook(text, text, text) to anon, authenticated;
grant execute on function public.delete_guestbook(bigint, text) to anon, authenticated;

-- ---------- 관리 화면 (/admin): 신랑·신부가 참석 의사를 조회 ----------
-- 관리 비밀번호는 bcrypt 해시로만 저장한다. 이 표는 누구에게도 권한을 주지 않아 함수로만 쓰인다.

create table if not exists public.admin_settings (
  id             int primary key default 1 check (id = 1),
  password_hash  text not null,
  updated_at     timestamptz not null default now()
);

alter table public.admin_settings enable row level security;
revoke all on public.admin_settings from anon, authenticated;

-- 비밀번호 정하기·바꾸기: SQL Editor 에서만 실행할 수 있다.
--   select public.set_admin_password('여기에-비밀번호');
create or replace function public.set_admin_password(p_password text)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  if p_password is null or char_length(p_password) < 4 then
    raise exception '관리 비밀번호는 4자 이상으로 정해주세요.';
  end if;
  insert into public.admin_settings (id, password_hash)
  values (1, crypt(p_password, gen_salt('bf', 10)))
  on conflict (id) do update set password_hash = excluded.password_hash, updated_at = now();
end;
$$;

-- 비밀번호가 맞으면 참석 의사 전체를 최신순으로 돌려준다. 읽기 전용.
create or replace function public.list_rsvp(p_password text)
returns setof public.rsvp
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  ok boolean;
begin
  select password_hash = crypt(coalesce(p_password, ''), password_hash) into ok
  from public.admin_settings where id = 1;

  if ok is not true then
    perform pg_sleep(1); -- 비밀번호를 마구 넣어보는 시도를 늦춘다
    raise exception '비밀번호가 올바르지 않습니다.';
  end if;

  return query select * from public.rsvp order by created_at desc, id desc;
end;
$$;

revoke all on function public.set_admin_password(text) from public, anon, authenticated;
revoke all on function public.list_rsvp(text) from public;
grant execute on function public.list_rsvp(text) to anon, authenticated;

-- 관리 화면에서 방명록 글 지우기: 글쓴이 비밀번호 대신 관리 비밀번호로 지운다.
create or replace function public.admin_delete_guestbook(p_password text, p_id bigint)
returns boolean
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  ok boolean;
  deleted int;
begin
  select password_hash = crypt(coalesce(p_password, ''), password_hash) into ok
  from public.admin_settings where id = 1;

  if ok is not true then
    perform pg_sleep(1);
    raise exception '비밀번호가 올바르지 않습니다.';
  end if;

  delete from public.guestbook where id = p_id;
  get diagnostics deleted = row_count;
  return deleted > 0;
end;
$$;

revoke all on function public.admin_delete_guestbook(text, bigint) from public;
grant execute on function public.admin_delete_guestbook(text, bigint) to anon, authenticated;

-- 관리 화면에서 참석 의사 지우기 (잘못 들어온 응답·중복 응답 정리용).
create or replace function public.admin_delete_rsvp(p_password text, p_id bigint)
returns boolean
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  ok boolean;
  deleted int;
begin
  select password_hash = crypt(coalesce(p_password, ''), password_hash) into ok
  from public.admin_settings where id = 1;

  if ok is not true then
    perform pg_sleep(1);
    raise exception '비밀번호가 올바르지 않습니다.';
  end if;

  delete from public.rsvp where id = p_id;
  get diagnostics deleted = row_count;
  return deleted > 0;
end;
$$;

revoke all on function public.admin_delete_rsvp(text, bigint) from public;
grant execute on function public.admin_delete_rsvp(text, bigint) to anon, authenticated;

-- ---------- 참석 의사 알림 (텔레그램) ----------
-- 새 참석 의사가 저장되면 텔레그램 봇으로 메시지를 보낸다. 설정하지 않으면 아무 일도 하지 않는다.
-- 봇 토큰은 이 표에만 저장하며, 누구에게도 권한을 주지 않아 아래 함수로만 쓰인다.

create extension if not exists pg_net;

create table if not exists public.notify_settings (
  id                int primary key default 1 check (id = 1),
  telegram_token    text not null,
  telegram_chat_id  text not null,
  updated_at        timestamptz not null default now()
);

alter table public.notify_settings enable row level security;
revoke all on public.notify_settings from anon, authenticated;

-- 알림 켜기·바꾸기: SQL Editor 에서만 실행할 수 있다.
--   select public.set_rsvp_notification('봇-토큰', '채팅-ID');
create or replace function public.set_rsvp_notification(p_token text, p_chat_id text)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  if coalesce(trim(p_token), '') = '' or coalesce(trim(p_chat_id), '') = '' then
    raise exception '봇 토큰과 채팅 ID를 모두 넣어주세요.';
  end if;
  insert into public.notify_settings (id, telegram_token, telegram_chat_id)
  values (1, trim(p_token), trim(p_chat_id))
  on conflict (id) do update
    set telegram_token = excluded.telegram_token,
        telegram_chat_id = excluded.telegram_chat_id,
        updated_at = now();
end;
$$;

-- 알림 끄기: select public.clear_rsvp_notification();
create or replace function public.clear_rsvp_notification()
returns void
language sql
security definer
set search_path = public
as $$
  delete from public.notify_settings where id = 1;
$$;

-- 텔레그램으로 한 줄 보내기. 설정이 없으면 false. 전송은 pg_net 이 뒤에서 처리한다.
create or replace function public.send_telegram(p_text text)
returns boolean
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  cfg public.notify_settings;
begin
  select * into cfg from public.notify_settings where id = 1;
  if not found then
    return false;
  end if;
  perform net.http_post(
    url := 'https://api.telegram.org/bot' || cfg.telegram_token || '/sendMessage',
    body := jsonb_build_object('chat_id', cfg.telegram_chat_id, 'text', p_text)
  );
  return true;
end;
$$;

-- 설정 확인용: select public.test_rsvp_notification();  → 텔레그램에 시험 메시지가 온다.
create or replace function public.test_rsvp_notification()
returns boolean
language sql
security definer
set search_path = public
as $$
  select public.send_telegram('참석 의사 알림이 연결되었습니다.');
$$;

create or replace function public.notify_rsvp()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  total int;
  line text;
begin
  select coalesce(sum(headcount), 0) into total from public.rsvp where attending;

  line := case new.side when 'groom' then '신랑측' else '신부측' end || ' ' || new.name || ' · ';
  if new.attending then
    line := line || '참석 ' || new.headcount || '명 · 식사 '
      || case new.meal when 'yes' then '함' when 'no' then '안 함' else '미정' end;
  else
    line := line || '불참';
  end if;

  perform public.send_telegram('[참석 의사] ' || line || E'\n지금까지 참석 ' || total || '명');
  return new;
exception when others then
  -- 알림이 실패해도 하객의 제출은 그대로 저장되게 한다.
  return new;
end;
$$;

drop trigger if exists rsvp_notify on public.rsvp;
create trigger rsvp_notify
  after insert on public.rsvp
  for each row execute function public.notify_rsvp();

revoke all on function public.set_rsvp_notification(text, text) from public, anon, authenticated;
revoke all on function public.clear_rsvp_notification() from public, anon, authenticated;
revoke all on function public.send_telegram(text) from public, anon, authenticated;
revoke all on function public.test_rsvp_notification() from public, anon, authenticated;
revoke all on function public.notify_rsvp() from public, anon, authenticated;

-- 참석 의사가 지워졌을 때도 알린다 (관리 화면에서 지우든 대시보드에서 지우든).
create or replace function public.notify_rsvp_deleted()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  total int;
  line text;
begin
  select coalesce(sum(headcount), 0) into total from public.rsvp where attending;

  line := case old.side when 'groom' then '신랑측' else '신부측' end || ' ' || old.name || ' · '
    || case when old.attending then '참석 ' || old.headcount || '명' else '불참' end;

  perform public.send_telegram('[응답 삭제] ' || line || E'\n지금까지 참석 ' || total || '명');
  return old;
exception when others then
  -- 알림이 실패해도 삭제는 그대로 진행되게 한다.
  return old;
end;
$$;

drop trigger if exists rsvp_notify_deleted on public.rsvp;
create trigger rsvp_notify_deleted
  after delete on public.rsvp
  for each row execute function public.notify_rsvp_deleted();

revoke all on function public.notify_rsvp_deleted() from public, anon, authenticated;

-- 방명록에 새 글이 올라오면 알린다 (장난 글·광고를 바로 보고 지울 수 있게).
create or replace function public.notify_guestbook()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  perform public.send_telegram('[방명록] ' || new.name || E'\n' || new.message);
  return new;
exception when others then
  -- 알림이 실패해도 글은 그대로 저장되게 한다.
  return new;
end;
$$;

drop trigger if exists guestbook_notify on public.guestbook;
create trigger guestbook_notify
  after insert on public.guestbook
  for each row execute function public.notify_guestbook();

revoke all on function public.notify_guestbook() from public, anon, authenticated;

-- ---------- 청첩장 내용 (편집 화면 /edit 에서 저장하면 바로 반영) ----------
-- 편집 화면에서 "저장"한 글·계좌·디자인 설정을 한 줄로 보관한다. 청첩장은 열릴 때 이 내용을 읽어 덮어쓴다.
-- 청첩장에 그대로 보이는 내용이라 읽기는 누구나 되고, 쓰기는 관리 비밀번호가 맞아야 아래 함수로만 된다.

create table if not exists public.site_config (
  id          int primary key default 1 check (id = 1),
  config      jsonb not null,
  updated_at  timestamptz not null default now()
);

alter table public.site_config enable row level security;

drop policy if exists "anyone can read site config" on public.site_config;
create policy "anyone can read site config" on public.site_config
  for select to anon, authenticated
  using (true);

revoke all on public.site_config from anon, authenticated;
grant select on public.site_config to anon, authenticated;

create or replace function public.publish_site_config(p_password text, p_config jsonb)
returns timestamptz
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  ok boolean;
  saved_at timestamptz := now();
  old jsonb;
  -- 알림에 적을 항목 이름 (이 순서대로 적는다)
  labels constant text[][] := array[
    ['groom', '신랑 정보'], ['bride', '신부 정보'], ['hostOrder', '이름 순서'], ['datetime', '예식 일시'],
    ['venue', '예식장·오시는 길'], ['greeting', '인사말'], ['cover', '표지'], ['gallery', '갤러리 사진'],
    ['accounts', '계좌'], ['wreathNotice', '안내 문구'], ['bgm', '배경음악'], ['share', '공유 설정'], ['theme', '디자인']
  ];
  item text[];
  label text;
  changed text[] := '{}';
  message text;
begin
  select password_hash = crypt(coalesce(p_password, ''), password_hash) into ok
  from public.admin_settings where id = 1;

  if ok is not true then
    perform pg_sleep(1);
    raise exception '비밀번호가 올바르지 않습니다.';
  end if;

  if p_config is null or jsonb_typeof(p_config) <> 'object' or octet_length(p_config::text) > 200000 then
    raise exception '저장할 내용이 올바르지 않습니다.';
  end if;

  select config into old from public.site_config where id = 1;

  insert into public.site_config (id, config, updated_at)
  values (1, p_config, saved_at)
  on conflict (id) do update set config = excluded.config, updated_at = excluded.updated_at;

  -- 무엇이 바뀌었는지 항목 이름으로 알린다. 알림이 실패해도 저장은 그대로 된다.
  begin
    if old is null then
      message := '편집 화면에서 내용이 처음 저장되어 청첩장에 반영되었습니다.';
    else
      foreach item slice 1 in array labels loop
        -- 예전에 저장한 내용에 없던 항목(예: 갤러리)은 무엇이 바뀌었는지 알 수 없어 건너뛴다.
        continue when not (old ? item[1]) and item[1] in ('gallery');
        if (old -> item[1]) is distinct from (p_config -> item[1]) then
          label := item[2];
          if item[1] = 'gallery' and jsonb_typeof(old -> 'gallery') = 'array' and jsonb_typeof(p_config -> 'gallery') = 'array' then
            if jsonb_array_length(old -> 'gallery') <> jsonb_array_length(p_config -> 'gallery') then
              label := label || ' (' || jsonb_array_length(old -> 'gallery') || '장 → ' || jsonb_array_length(p_config -> 'gallery') || '장)';
            else
              label := label || ' (순서·사진 변경)';
            end if;
          end if;
          changed := changed || label;
        end if;
      end loop;
      if array_length(changed, 1) is null then
        message := null; -- 바뀐 것 없이 다시 저장한 경우는 알리지 않는다
      else
        message := '바뀐 항목: ' || array_to_string(changed, ', ');
      end if;
    end if;
    if message is not null then
      perform public.send_telegram('[청첩장 수정] ' || message);
    end if;
  exception when others then
    null;
  end;

  return saved_at;
end;
$$;

-- 저장한 내용을 지우고 배포된 wedding.js 내용으로 되돌리기: SQL Editor 에서만 실행할 수 있다.
--   select public.clear_site_config();
create or replace function public.clear_site_config()
returns void
language sql
security definer
set search_path = public
as $$
  delete from public.site_config where id = 1;
$$;

revoke all on function public.publish_site_config(text, jsonb) from public;
grant execute on function public.publish_site_config(text, jsonb) to anon, authenticated;
revoke all on function public.clear_site_config() from public, anon, authenticated;

-- ---------- 첨부 파일 (편집 화면에서 올린 사진) ----------
-- 편집 화면에서 첨부한 사진은 Storage 의 공개 버킷에 올라가고, 청첩장은 그 주소로 보여준다.
-- (음악은 파일이 커서 올리지 않는다. 배포된 파일을 쓴다)
-- 아무나 올리지 못하도록, 관리 비밀번호가 맞을 때만 10분짜리 업로드 허가(ticket)를 내준다.
-- 허가 번호와 같은 이름의 폴더에만 올릴 수 있다. 읽기는 공개 주소로 누구나 된다.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('wedding-media', 'wedding-media', true, 15728640, array['image/jpeg'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

create table if not exists public.upload_tickets (
  token       uuid primary key default gen_random_uuid(),
  expires_at  timestamptz not null
);

alter table public.upload_tickets enable row level security;
revoke all on public.upload_tickets from anon, authenticated;

create or replace function public.open_upload(p_password text)
returns text
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  ok boolean;
  ticket uuid;
begin
  select password_hash = crypt(coalesce(p_password, ''), password_hash) into ok
  from public.admin_settings where id = 1;

  if ok is not true then
    perform pg_sleep(1);
    raise exception '비밀번호가 올바르지 않습니다.';
  end if;

  delete from public.upload_tickets where expires_at < now();
  insert into public.upload_tickets (expires_at) values (now() + interval '10 minutes') returning token into ticket;
  return ticket::text;
end;
$$;

-- 올리려는 파일의 첫 폴더 이름이 아직 유효한 허가 번호인지 확인한다 (아래 정책에서 쓴다).
create or replace function public.upload_allowed(p_name text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.upload_tickets
    where token::text = split_part(p_name, '/', 1) and expires_at > now()
  );
$$;

revoke all on function public.open_upload(text) from public;
grant execute on function public.open_upload(text) to anon, authenticated;
revoke all on function public.upload_allowed(text) from public;
grant execute on function public.upload_allowed(text) to anon, authenticated;

drop policy if exists "upload wedding media with ticket" on storage.objects;
create policy "upload wedding media with ticket" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'wedding-media' and public.upload_allowed(name));
