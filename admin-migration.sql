-- ============================================
-- 管理者画面と受付（登録だけ）画面の分離 移行SQL（2026-12-03）
-- ・部屋名＋合言葉 …… 受付画面（kanpa-register.html）で使う。カンパの登録と企画名の取得だけできる
-- ・管理者パスワード …… 管理者画面（kanpa-app.html）で使う。一覧・編集・削除・集計などすべて
-- 既存の管理系RPCはすべて room_ok() で認証しているので、room_ok() を「管理者パスワード」の確認に
-- 切り替えることで、関数を個別に書き換えずに管理者専用にする。
-- 適用は2段階：
--   【段階A】新しい列・関数を追加。room_ok は「合言葉 または 管理者パスワード」で通す（移行期間）
--   【段階B】画面の公開後に実行。room_ok を「管理者パスワードのみ」にする
-- ============================================

-- ===== 【段階A】 =====
alter table rooms add column if not exists admin_hash text;

-- 合言葉の確認（受付用）
create or replace function room_member_ok(rid uuid, p_pass text) returns boolean language sql security definer set search_path = public, extensions as $$
  select exists (select 1 from rooms where id = rid and pass_hash = crypt(p_pass, pass_hash));
$$;

-- 管理者パスワードの確認
create or replace function room_admin_ok(rid uuid, p_admin text) returns boolean language sql security definer set search_path = public, extensions as $$
  select exists (select 1 from rooms where id = rid and admin_hash is not null and admin_hash = crypt(p_admin, admin_hash));
$$;

-- 移行期間の room_ok：合言葉 または 管理者パスワード
create or replace function room_ok(rid uuid, p_pass text) returns boolean language sql security definer set search_path = public, extensions as $$
  select room_member_ok(rid, p_pass) or room_admin_ok(rid, p_pass);
$$;

-- 管理者パスワードが設定済みか（合言葉が正しいときだけ答える）
create or replace function room_admin_status(rid uuid, p_pass text) returns boolean language sql security definer set search_path = public, extensions as $$
  select case when room_member_ok(rid, p_pass) then (select admin_hash is not null from rooms where id = rid) else null end;
$$;

-- 管理者パスワードの確認（画面のログイン用）
create or replace function room_admin_check(rid uuid, p_admin text) returns boolean language sql security definer set search_path = public, extensions as $$
  select room_admin_ok(rid, p_admin);
$$;

-- 管理者パスワードの設定・変更
-- 未設定なら合言葉だけで設定できる（最初の1回）。設定済みなら今の管理者パスワードが必要
create or replace function room_set_admin(rid uuid, p_pass text, p_new text, p_old text default null) returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare cur text;
begin
  if not room_member_ok(rid, p_pass) then raise exception 'unauthorized'; end if;
  if p_new is null or length(p_new) < 4 then raise exception 'admin password too short'; end if;
  select admin_hash into cur from rooms where id = rid;
  if cur is not null and (p_old is null or cur <> crypt(p_old, cur)) then raise exception 'admin already set'; end if;
  update rooms set admin_hash = crypt(p_new, gen_salt('bf')) where id = rid;
  return true;
end; $$;

-- 受付画面用：企画の一覧（id と名前だけ）
create or replace function room_projects(rid uuid, p_pass text) returns json language sql security definer set search_path = public, extensions as $$
  select case when room_member_ok(rid, p_pass) or room_admin_ok(rid, p_pass) then (
    select coalesce(json_agg(t), '[]'::json) from (select id, name from projects where room_id = rid order by created_at) t
  ) else null end;
$$;

-- カンパ登録：合言葉（受付画面）でも管理者パスワード（管理者画面）でも登録できる
create or replace function room_add_donation(rid uuid, p_pass text, pid uuid, pname text, pusername text, pamount integer, pmethod text, precipient text, pmemo text, pdate date) returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if not (room_member_ok(rid, p_pass) or room_admin_ok(rid, p_pass)) then raise exception 'unauthorized'; end if;
  if not exists (select 1 from projects where id = pid and room_id = rid) then raise exception 'invalid project'; end if;
  if length(trim(coalesce(pname, ''))) = 0 or pamount is null or pamount < 1 then raise exception 'invalid input'; end if;
  insert into donations (project_id, name, username, amount, method, recipient, memo, date)
    values (pid, trim(pname), trim(coalesce(pusername, '')), pamount, pmethod, trim(coalesce(precipient, '')), trim(coalesce(pmemo, '')), coalesce(pdate, (now() at time zone 'Asia/Tokyo')::date));
end; $$;

-- ===== 【段階A2】受付画面でQR受付を扱う（2026-12-04 追加） =====
-- 受付画面（合言葉）でも：QRの表示（トークン取得）、受付待ちの一覧・修正・承認・却下ができる
-- QR受付の開始・停止・作り直し（room_intake_start / room_intake_stop）は管理者のみ（room_ok のまま）

drop function if exists room_projects(uuid, text);
create or replace function room_projects(rid uuid, p_pass text) returns json language sql security definer set search_path = public, extensions as $$
  select case when room_member_ok(rid, p_pass) or room_admin_ok(rid, p_pass) then (
    select coalesce(json_agg(t), '[]'::json) from (select id, name, intake_token from projects where room_id = rid order by created_at) t
  ) else null end;
$$;

create or replace function room_intake_list(rid uuid, p_pass text) returns json language sql security definer set search_path = public, extensions as $$
  select case when room_member_ok(rid, p_pass) or room_admin_ok(rid, p_pass) then (
    select coalesce(json_agg(t), '[]'::json) from (
      select e.* from intake_entries e join projects p on p.id = e.project_id
      where p.room_id = rid order by e.created_at
    ) t
  ) else null end;
$$;

create or replace function room_intake_update(rid uuid, p_pass text, eid uuid, pname text, pusername text, pamount integer, pmethod text, pmemo text) returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if not (room_member_ok(rid, p_pass) or room_admin_ok(rid, p_pass)) then raise exception 'unauthorized'; end if;
  if length(trim(coalesce(pname, ''))) = 0 then raise exception 'invalid name'; end if;
  if pamount is null or pamount < 1 then raise exception 'invalid amount'; end if;
  update intake_entries e set name = trim(pname), username = trim(coalesce(pusername, '')), amount = pamount, method = pmethod, memo = trim(coalesce(pmemo, ''))
    from projects p where e.id = eid and p.id = e.project_id and p.room_id = rid;
end; $$;

create or replace function room_intake_approve(rid uuid, p_pass text, eid uuid, precipient text default '') returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if not (room_member_ok(rid, p_pass) or room_admin_ok(rid, p_pass)) then raise exception 'unauthorized'; end if;
  insert into donations (project_id, name, username, amount, method, recipient, memo, date)
    select e.project_id, e.name, e.username, e.amount, e.method, trim(coalesce(precipient, '')), coalesce(e.memo, ''), (e.created_at at time zone 'Asia/Tokyo')::date
    from intake_entries e join projects p on p.id = e.project_id
    where e.id = eid and p.room_id = rid;
  delete from intake_entries e using projects p where e.id = eid and p.id = e.project_id and p.room_id = rid;
end; $$;

create or replace function room_intake_reject(rid uuid, p_pass text, eid uuid) returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if not (room_member_ok(rid, p_pass) or room_admin_ok(rid, p_pass)) then raise exception 'unauthorized'; end if;
  delete from intake_entries e using projects p where e.id = eid and p.id = e.project_id and p.room_id = rid;
end; $$;

-- ===== 【段階B】画面を公開した後に実行 =====
-- create or replace function room_ok(rid uuid, p_pass text) returns boolean language sql security definer set search_path = public, extensions as $$
--   select room_admin_ok(rid, p_pass);
-- $$;
