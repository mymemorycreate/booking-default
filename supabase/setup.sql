-- =====================================================================
-- Meeting Room Booking — Supabase backend setup
-- Run once in: Supabase Dashboard → SQL Editor → New query → Run
-- Safe to re-run (uses IF NOT EXISTS / CREATE OR REPLACE).
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
-- 1. TABLES (RLS on, no policies: the browser can only use the RPCs)
-- ---------------------------------------------------------------------
create table if not exists public.meeting_rooms (
  id             text primary key default ('room-' || substr(md5(gen_random_uuid()::text), 1, 10)),
  room_code      text not null default '',
  room_name      text not null,
  location       text not null default '',
  capacity       integer not null default 0,
  open_time      time not null default '08:00',
  close_time     time not null default '22:00',
  layouts        jsonb not null default '[]'::jsonb,
  description    text not null default '',
  status         text not null default 'active'
                 check (status in ('active','temporarily_closed','maintenance','hidden','archived')),
  closure_reason text not null default '',
  closed_from    date,
  closed_until   date,
  display_order  integer not null default 0,
  updated_by     text not null default '',
  updated_at     timestamptz not null default now(),
  created_at     timestamptz not null default now()
);

create table if not exists public.restaurants (like public.meeting_rooms including all);
alter table public.restaurants alter column id
  set default ('rest-' || substr(md5(gen_random_uuid()::text), 1, 10));

create table if not exists public.meeting_bookings (
  id                       uuid primary key default gen_random_uuid(),
  request_number           text not null unique,
  edit_token               uuid not null default gen_random_uuid(),
  full_name                text not null,
  phone                    text not null default '',
  email                    text not null default '',
  person_type              text not null default '',
  department               text not null default '',
  company_name             text not null default '',
  guest_type               text not null default '',
  requester_signature_path text not null default '',
  room_id                  text not null,
  room_name                text not null default '',
  room_layout              text not null default '',
  start_date               date not null,
  end_date                 date not null,
  start_time               time not null,
  end_time                 time not null,
  attendees                integer not null default 0,
  welcome_sign             text not null default '',
  coffee_break             integer not null default 0,
  lunch                    integer not null default 0,
  restaurant               text not null default '',
  purpose                  text not null default '',
  need_hk                  boolean not null default true,
  hk_detail                text not null default '',
  hk_other_detail          text not null default '',
  need_it                  boolean not null default false,
  it_detail                text not null default '',
  it_other_detail          text not null default '',
  need_en                  boolean not null default false,
  en_detail                text not null default '',
  en_other_detail          text not null default '',
  remark                   text not null default '',
  attachment_files         jsonb not null default '[]'::jsonb,
  status                   text not null default 'Pending'
                           check (status in ('Pending','Approved','Rejected')),
  approved_by              text,
  approved_at              timestamptz,
  reject_reason            text,
  rejected_by              text,
  rejected_at              timestamptz,
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now()
);
create index if not exists meeting_bookings_room_dates_idx
  on public.meeting_bookings (room_id, start_date, end_date);

create table if not exists public.backoffice_users (
  id            uuid primary key default gen_random_uuid(),
  username      text not null unique,
  password_hash text,
  display_name  text not null default 'ASST.FB',
  department    text not null default 'FB',
  is_active     boolean not null default true,
  created_at    timestamptz not null default now()
);

create table if not exists public.backoffice_sessions (
  token      uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.backoffice_users(id) on delete cascade,
  expires_at timestamptz not null,
  created_at timestamptz not null default now()
);

alter table public.meeting_rooms        enable row level security;
alter table public.restaurants          enable row level security;
alter table public.meeting_bookings     enable row level security;
alter table public.backoffice_users     enable row level security;
alter table public.backoffice_sessions  enable row level security;

-- ---------------------------------------------------------------------
-- 2. HELPERS
-- ---------------------------------------------------------------------
create or replace function public._bo_user(p_token text)
returns public.backoffice_users
language plpgsql security definer set search_path = public, extensions as $$
declare v_user public.backoffice_users;
begin
  if p_token is null or p_token !~ '^[0-9a-fA-F-]{36}$' then return null; end if;
  select u.* into v_user
    from public.backoffice_sessions s
    join public.backoffice_users u on u.id = s.user_id
   where s.token = p_token::uuid and s.expires_at > now() and u.is_active;
  return v_user;
end $$;

create or replace function public._expired()
returns jsonb language sql immutable as $$
  select jsonb_build_object('success', false, 'code', 'SESSION_EXPIRED',
                            'message', 'Session หมดอายุ กรุณาเข้าสู่ระบบใหม่')
$$;

create or replace function public._venue_json(r jsonb)
returns jsonb language sql immutable as $$
  select (r - 'created_at')
         || jsonb_build_object('open_time', left(r->>'open_time', 5), 'close_time', left(r->>'close_time', 5))
$$;

-- Admin-only (SQL Editor): set or reset a back-office password.
create or replace function public.set_backoffice_password(p_username text, p_password text)
returns text language plpgsql security definer set search_path = public, extensions as $$
begin
  if length(coalesce(p_password, '')) < 4 then
    raise exception 'Password must be at least 4 characters';
  end if;
  insert into public.backoffice_users (username, password_hash)
  values (lower(trim(p_username)), crypt(p_password, gen_salt('bf')))
  on conflict (username) do update set password_hash = excluded.password_hash, is_active = true;
  delete from public.backoffice_sessions s using public.backoffice_users u
   where s.user_id = u.id and u.username = lower(trim(p_username));
  return 'Password set for ' || lower(trim(p_username));
end $$;

-- ---------------------------------------------------------------------
-- 3. PUBLIC RPCs (booking page)
-- ---------------------------------------------------------------------
create or replace function public.get_booking_calendar()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'request_number', b.request_number, 'room_id', b.room_id, 'room_name', b.room_name,
           'start_date', b.start_date, 'end_date', b.end_date,
           'start_time', to_char(b.start_time, 'HH24:MI'), 'end_time', to_char(b.end_time, 'HH24:MI'),
           'booker_name', b.full_name, 'status', b.status)
         order by b.start_date, b.start_time), '[]'::jsonb)
    from public.meeting_bookings b
   where b.status in ('Pending', 'Approved')
     and b.end_date >= current_date - 60
$$;

create or replace function public.get_active_meeting_rooms()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', r.id, 'room_name', r.room_name, 'capacity', r.capacity, 'location', r.location,
           'open_time', to_char(r.open_time, 'HH24:MI'), 'close_time', to_char(r.close_time, 'HH24:MI'),
           'layouts', r.layouts)
         order by r.display_order, r.room_name), '[]'::jsonb)
    from public.meeting_rooms r
   where r.status = 'active'
      or (r.status = 'temporarily_closed'
          and not (current_date between coalesce(r.closed_from, '-infinity'::date)
                                    and coalesce(r.closed_until, 'infinity'::date)))
$$;

create or replace function public.create_meeting_booking(p_booking jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  b          jsonb := coalesce(p_booking, '{}'::jsonb);
  v_room     public.meeting_rooms;
  v_sd date; v_ed date; v_st time; v_et time;
  v_conflict public.meeting_bookings;
  v_seq int; v_req text; v_row public.meeting_bookings;
begin
  if coalesce(trim(b->>'full_name'), '') = '' then
    return jsonb_build_object('success', false, 'message', 'กรุณากรอกชื่อผู้จอง');
  end if;
  begin
    v_sd := (b->>'start_date')::date;  v_ed := coalesce(nullif(b->>'end_date', '')::date, v_sd);
    v_st := (b->>'start_time')::time;  v_et := (b->>'end_time')::time;
  exception when others then
    return jsonb_build_object('success', false, 'message', 'วันที่หรือเวลาไม่ถูกต้อง');
  end;
  if v_sd is null or v_st is null or v_et is null or v_ed < v_sd or v_et <= v_st then
    return jsonb_build_object('success', false, 'message', 'ช่วงวันที่หรือเวลาไม่ถูกต้อง');
  end if;

  select * into v_room from public.meeting_rooms where id = b->>'room_id';
  if not found or v_room.status in ('archived', 'hidden', 'maintenance') then
    return jsonb_build_object('success', false, 'message', 'ไม่พบห้องประชุม หรือห้องไม่เปิดให้จอง');
  end if;

  perform pg_advisory_xact_lock(hashtext('room:' || v_room.id));

  select * into v_conflict from public.meeting_bookings x
   where x.room_id = v_room.id and x.status in ('Pending', 'Approved')
     and x.start_date <= v_ed and x.end_date >= v_sd
     and x.start_time < v_et and x.end_time > v_st
   order by x.start_date limit 1;
  if found then
    return jsonb_build_object('success', false, 'conflict', true,
      'message', 'ช่วงเวลานี้มีผู้จองแล้ว',
      'conflictData', jsonb_build_object(
        'RoomName', v_conflict.room_name, 'BookingDate', greatest(v_conflict.start_date, v_sd),
        'StartTime', to_char(v_conflict.start_time, 'HH24:MI'),
        'EndTime', to_char(v_conflict.end_time, 'HH24:MI')));
  end if;

  perform pg_advisory_xact_lock(hashtext('request_number'));
  select count(*) + 1 into v_seq from public.meeting_bookings
   where (created_at at time zone 'Asia/Bangkok')::date = (now() at time zone 'Asia/Bangkok')::date;
  v_req := 'MR' || to_char(now() at time zone 'Asia/Bangkok', 'YYYYMMDD') || '-' || lpad(v_seq::text, 3, '0');
  while exists (select 1 from public.meeting_bookings where request_number = v_req) loop
    v_seq := v_seq + 1;
    v_req := 'MR' || to_char(now() at time zone 'Asia/Bangkok', 'YYYYMMDD') || '-' || lpad(v_seq::text, 3, '0');
  end loop;

  insert into public.meeting_bookings (
    request_number, full_name, phone, email, person_type, department, company_name, guest_type,
    requester_signature_path, room_id, room_name, room_layout, start_date, end_date, start_time, end_time,
    attendees, welcome_sign, coffee_break, lunch, restaurant, purpose,
    need_hk, hk_detail, hk_other_detail, need_it, it_detail, it_other_detail,
    need_en, en_detail, en_other_detail, remark)
  values (
    v_req, trim(b->>'full_name'), coalesce(b->>'phone', ''), coalesce(b->>'email', ''),
    coalesce(b->>'person_type', ''), coalesce(b->>'department', ''), coalesce(b->>'company_name', ''),
    coalesce(b->>'guest_type', ''), coalesce(b->>'requester_signature_path', ''),
    v_room.id, v_room.room_name, coalesce(b->>'room_layout', ''), v_sd, v_ed, v_st, v_et,
    coalesce(nullif(b->>'attendees', '')::numeric, 0)::int, coalesce(b->>'welcome_sign', ''),
    coalesce(nullif(b->>'coffee_break', '')::numeric, 0)::int, coalesce(nullif(b->>'lunch', '')::numeric, 0)::int,
    coalesce(b->>'restaurant', ''), coalesce(b->>'purpose', ''),
    coalesce((b->>'need_hk')::boolean, true), coalesce(b->>'hk_detail', ''), coalesce(b->>'hk_other_detail', ''),
    coalesce((b->>'need_it')::boolean, false), coalesce(b->>'it_detail', ''), coalesce(b->>'it_other_detail', ''),
    coalesce((b->>'need_en')::boolean, false), coalesce(b->>'en_detail', ''), coalesce(b->>'en_other_detail', ''),
    coalesce(b->>'remark', ''))
  returning * into v_row;

  return jsonb_build_object('success', true, 'bookingId', v_row.id, 'requestNumber', v_row.request_number,
                            'editToken', v_row.edit_token, 'status', v_row.status);
end $$;

create or replace function public.attach_meeting_files(p_booking_id text, p_edit_token text, p_files jsonb)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if p_booking_id !~ '^[0-9a-fA-F-]{36}$' or p_edit_token !~ '^[0-9a-fA-F-]{36}$'
     or jsonb_typeof(p_files) <> 'array' then
    return false;
  end if;
  update public.meeting_bookings
     set attachment_files = attachment_files || p_files, updated_at = now()
   where id = p_booking_id::uuid and edit_token = p_edit_token::uuid
     and created_at > now() - interval '1 hour';
  return found;
end $$;

-- ---------------------------------------------------------------------
-- 4. BACK-OFFICE RPCs (login, approve, dashboard, manage rooms)
-- ---------------------------------------------------------------------
create or replace function public.backoffice_login(p_username text, p_password text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_user public.backoffice_users; v_token uuid; v_exp timestamptz := now() + interval '12 hours';
begin
  -- First login for an account with no password yet: the password typed becomes its password.
  update public.backoffice_users
     set password_hash = crypt(p_password, gen_salt('bf'))
   where username = lower(trim(coalesce(p_username, ''))) and is_active
     and password_hash is null and length(coalesce(p_password, '')) >= 4;
  select * into v_user from public.backoffice_users
   where username = lower(trim(coalesce(p_username, ''))) and is_active and password_hash is not null;
  if not found or v_user.password_hash <> crypt(coalesce(p_password, ''), v_user.password_hash) then
    perform pg_sleep(0.5);
    return jsonb_build_object('success', false, 'message', 'Username หรือ Password ไม่ถูกต้อง');
  end if;
  delete from public.backoffice_sessions where expires_at < now();
  insert into public.backoffice_sessions (user_id, expires_at) values (v_user.id, v_exp) returning token into v_token;
  return jsonb_build_object('success', true, 'token', v_token, 'expiresAt', v_exp,
                            'displayName', v_user.display_name, 'department', v_user.department,
                            'username', v_user.username);
end $$;

create or replace function public.backoffice_logout(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if p_token ~ '^[0-9a-fA-F-]{36}$' then
    delete from public.backoffice_sessions where token = p_token::uuid;
  end if;
  return jsonb_build_object('success', true);
end $$;

create or replace function public.get_backoffice_bookings(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if (public._bo_user(p_token)).id is null then return public._expired(); end if;
  return jsonb_build_object('success', true, 'data', coalesce((
    select jsonb_agg(
             (to_jsonb(b) - 'edit_token' - 'id')
             || jsonb_build_object('start_time', to_char(b.start_time, 'HH24:MI'),
                                   'end_time', to_char(b.end_time, 'HH24:MI'),
                                   'rejected_reason', b.reject_reason)
             order by b.created_at desc)
      from public.meeting_bookings b), '[]'::jsonb));
end $$;

create or replace function public.update_meeting_booking_status(
  p_token text, p_request_number text, p_status text, p_approved_by text default null, p_reject_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_user public.backoffice_users; v_by text;
begin
  v_user := public._bo_user(p_token);
  if v_user.id is null then return public._expired(); end if;
  if p_status not in ('Pending', 'Approved', 'Rejected') then
    return jsonb_build_object('success', false, 'message', 'สถานะไม่ถูกต้อง');
  end if;
  v_by := coalesce(nullif(trim(p_approved_by), ''), v_user.display_name);
  update public.meeting_bookings set
      status        = p_status,
      approved_by   = case when p_status = 'Approved' then v_by end,
      approved_at   = case when p_status = 'Approved' then now() end,
      rejected_by   = case when p_status = 'Rejected' then v_by end,
      rejected_at   = case when p_status = 'Rejected' then now() end,
      reject_reason = case when p_status = 'Rejected' then coalesce(p_reject_reason, '') end,
      updated_at    = now()
   where request_number = p_request_number;
  if not found then
    return jsonb_build_object('success', false, 'message', 'ไม่พบรายการจอง ' || coalesce(p_request_number, ''));
  end if;
  return jsonb_build_object('success', true, 'requestNumber', p_request_number, 'status', p_status);
end $$;

-- Rooms & restaurants share one implementation (p_kind = 'room' | 'restaurant')
create or replace function public._bo_get_venues(p_token text, p_kind text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  if (public._bo_user(p_token)).id is null then return public._expired(); end if;
  if p_kind = 'restaurant' then
    select coalesce(jsonb_agg(public._venue_json(to_jsonb(r)) order by r.display_order, r.room_name), '[]')
      into v from public.restaurants r;
  else
    select coalesce(jsonb_agg(public._venue_json(to_jsonb(r)) order by r.display_order, r.room_name), '[]')
      into v from public.meeting_rooms r;
  end if;
  return jsonb_build_object('success', true, 'data', v);
end $$;

create or replace function public._bo_save_venue(
  p_kind text, p_token text, p_id text, p_room_code text, p_room_name text, p_location text,
  p_capacity integer, p_open_time text, p_close_time text, p_layouts jsonb, p_description text,
  p_status text, p_closure_reason text, p_closed_from text, p_closed_until text,
  p_display_order integer, p_updated_by text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_user public.backoffice_users; v_tbl text; v_id text; v_by text;
begin
  v_user := public._bo_user(p_token);
  if v_user.id is null then return public._expired(); end if;
  if coalesce(trim(p_room_name), '') = '' then
    return jsonb_build_object('success', false, 'message', 'กรุณากรอกชื่อห้อง');
  end if;
  if coalesce(p_status, 'active') not in ('active','temporarily_closed','maintenance','hidden','archived') then
    return jsonb_build_object('success', false, 'message', 'สถานะห้องไม่ถูกต้อง');
  end if;
  v_tbl := case when p_kind = 'restaurant' then 'restaurants' else 'meeting_rooms' end;
  v_by  := coalesce(nullif(trim(p_updated_by), ''), v_user.display_name);

  if nullif(trim(coalesce(p_id, '')), '') is null then
    execute format('insert into public.%I (room_code, room_name, location, capacity, open_time, close_time,
                      layouts, description, status, closure_reason, closed_from, closed_until, display_order, updated_by)
                    values ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14) returning id', v_tbl)
      into v_id
      using coalesce(p_room_code, ''), trim(p_room_name), coalesce(p_location, ''), coalesce(p_capacity, 0),
            coalesce(nullif(p_open_time, '')::time, '08:00'), coalesce(nullif(p_close_time, '')::time, '22:00'),
            coalesce(p_layouts, '[]'::jsonb), coalesce(p_description, ''), coalesce(p_status, 'active'),
            coalesce(p_closure_reason, ''), nullif(p_closed_from, '')::date, nullif(p_closed_until, '')::date,
            coalesce(p_display_order, 0), v_by;
  else
    execute format('update public.%I set room_code=$2, room_name=$3, location=$4, capacity=$5, open_time=$6,
                      close_time=$7, layouts=$8, description=$9, status=$10, closure_reason=$11, closed_from=$12,
                      closed_until=$13, display_order=$14, updated_by=$15, updated_at=now()
                    where id=$1 returning id', v_tbl)
      into v_id
      using p_id, coalesce(p_room_code, ''), trim(p_room_name), coalesce(p_location, ''), coalesce(p_capacity, 0),
            coalesce(nullif(p_open_time, '')::time, '08:00'), coalesce(nullif(p_close_time, '')::time, '22:00'),
            coalesce(p_layouts, '[]'::jsonb), coalesce(p_description, ''), coalesce(p_status, 'active'),
            coalesce(p_closure_reason, ''), nullif(p_closed_from, '')::date, nullif(p_closed_until, '')::date,
            coalesce(p_display_order, 0), v_by;
    if v_id is null then
      return jsonb_build_object('success', false, 'message', 'ไม่พบห้องที่ต้องการแก้ไข');
    end if;
  end if;
  return jsonb_build_object('success', true, 'id', v_id);
end $$;

create or replace function public._bo_archive_venue(p_kind text, p_token text, p_id text, p_updated_by text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_user public.backoffice_users; v_id text;
begin
  v_user := public._bo_user(p_token);
  if v_user.id is null then return public._expired(); end if;
  execute format('update public.%I set status = ''archived'', updated_by = $2, updated_at = now()
                  where id = $1 returning id',
                 case when p_kind = 'restaurant' then 'restaurants' else 'meeting_rooms' end)
    into v_id using p_id, coalesce(nullif(trim(p_updated_by), ''), v_user.display_name);
  if v_id is null then return jsonb_build_object('success', false, 'message', 'ไม่พบห้อง'); end if;
  return jsonb_build_object('success', true, 'id', v_id);
end $$;

-- Public wrappers with the exact names/parameters the web pages call
create or replace function public.get_backoffice_rooms(p_token text) returns jsonb
language sql security definer set search_path = public as $$ select public._bo_get_venues(p_token, 'room') $$;
create or replace function public.get_backoffice_restaurants(p_token text) returns jsonb
language sql security definer set search_path = public as $$ select public._bo_get_venues(p_token, 'restaurant') $$;

create or replace function public.save_backoffice_room(
  p_token text, p_id text, p_room_code text, p_room_name text, p_location text, p_capacity integer,
  p_open_time text, p_close_time text, p_layouts jsonb, p_description text, p_status text,
  p_closure_reason text, p_closed_from text, p_closed_until text, p_display_order integer, p_updated_by text)
returns jsonb language sql security definer set search_path = public as $$
  select public._bo_save_venue('room', p_token, p_id, p_room_code, p_room_name, p_location, p_capacity,
    p_open_time, p_close_time, p_layouts, p_description, p_status, p_closure_reason, p_closed_from,
    p_closed_until, p_display_order, p_updated_by) $$;

create or replace function public.save_backoffice_restaurant(
  p_token text, p_id text, p_room_code text, p_room_name text, p_location text, p_capacity integer,
  p_open_time text, p_close_time text, p_layouts jsonb, p_description text, p_status text,
  p_closure_reason text, p_closed_from text, p_closed_until text, p_display_order integer, p_updated_by text)
returns jsonb language sql security definer set search_path = public as $$
  select public._bo_save_venue('restaurant', p_token, p_id, p_room_code, p_room_name, p_location, p_capacity,
    p_open_time, p_close_time, p_layouts, p_description, p_status, p_closure_reason, p_closed_from,
    p_closed_until, p_display_order, p_updated_by) $$;

create or replace function public.archive_backoffice_room(p_token text, p_id text, p_updated_by text)
returns jsonb language sql security definer set search_path = public as $$
  select public._bo_archive_venue('room', p_token, p_id, p_updated_by) $$;
create or replace function public.archive_backoffice_restaurant(p_token text, p_id text, p_updated_by text)
returns jsonb language sql security definer set search_path = public as $$
  select public._bo_archive_venue('restaurant', p_token, p_id, p_updated_by) $$;

-- ---------------------------------------------------------------------
-- 5. PERMISSIONS: browser (anon) may call only the page RPCs
-- ---------------------------------------------------------------------
revoke all on all functions in schema public from public, anon, authenticated;
grant execute on function
  public.get_booking_calendar(), public.get_active_meeting_rooms(),
  public.create_meeting_booking(jsonb), public.attach_meeting_files(text, text, jsonb),
  public.backoffice_login(text, text), public.backoffice_logout(text),
  public.get_backoffice_bookings(text),
  public.update_meeting_booking_status(text, text, text, text, text),
  public.get_backoffice_rooms(text), public.get_backoffice_restaurants(text),
  public.save_backoffice_room(text, text, text, text, text, integer, text, text, jsonb, text, text, text, text, text, integer, text),
  public.save_backoffice_restaurant(text, text, text, text, text, integer, text, text, jsonb, text, text, text, text, text, integer, text),
  public.archive_backoffice_room(text, text, text), public.archive_backoffice_restaurant(text, text, text)
to anon, authenticated;

-- ---------------------------------------------------------------------
-- 6. STORAGE: private buckets for attachments and signatures
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit)
values ('meeting-attachments', 'meeting-attachments', false, 8388608),
       ('requester_signature_path', 'requester_signature_path', false, 2097152)
on conflict (id) do nothing;

drop policy if exists "booking upload" on storage.objects;
create policy "booking upload" on storage.objects for insert to anon, authenticated
  with check (bucket_id in ('meeting-attachments', 'requester_signature_path'));

-- Needed so the approve page can create signed links to view files.
drop policy if exists "booking read" on storage.objects;
create policy "booking read" on storage.objects for select to anon, authenticated
  using (bucket_id in ('meeting-attachments', 'requester_signature_path'));

-- ---------------------------------------------------------------------
-- 7. Admin account (password is set separately, see README)
-- ---------------------------------------------------------------------
insert into public.backoffice_users (username, display_name, department)
values ('admin', 'ASST.FB', 'FB') on conflict (username) do nothing;
