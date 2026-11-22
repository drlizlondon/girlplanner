-- QM-8: let a reader the owner trusts (Queen Mode, from a Save My Summary entry)
-- ADD TO-DOS straight into the owner's task list. Founder ruling 2026-11-21.
-- Additive and idempotent: two new nullable columns on public.tasks, one new
-- index, one new function. Nothing is dropped; no existing row changes.
--
-- Trust model (same as assistant_summary, 20261109090000_completed_today.sql):
--  * The owner is resolved FROM THE KEY (SHA-256 hash lookup, key not revoked);
--    a caller-supplied user id is never accepted.
--  * The function only INSERTS into public.tasks for that owner. It cannot read,
--    update or delete anything.
--  * Capped at 10 tasks per call. One entry never makes tasks twice.
--  * Every title it stores starts with a crown, '👑 ' (founder 2026-11-21).

create extension if not exists pgcrypto with schema extensions;

-- Where an assistant-made task came from ('assistant:sms' from a Save My Summary
-- entry, 'assistant:commander' from Portfolio Commander). Null for every existing task and for
-- every task the owner makes herself.
alter table public.tasks add column if not exists source text;
alter table public.tasks add column if not exists source_ref text;
alter table public.tasks drop constraint if exists tasks_source_check;
alter table public.tasks add constraint tasks_source_check check (
  (source is null and source_ref is null)
  or (source = 'assistant:sms'
      and coalesce(source_ref ~ '^sms:[0-9a-fA-F-]{36}$', false)
      and left(title, 1) = '👑')
  or (source = 'assistant:commander'
      and coalesce(source_ref ~ '^pc:[a-z0-9-]{1,80}$', false)
      and left(title, 1) = '👑'));

-- Backstop: the same entry cannot hold two tasks with the same wording.
create unique index if not exists tasks_assistant_source_uniq
  on public.tasks (user_id, source_ref, (lower(regexp_replace(btrim(title), '\s+', ' ', 'g'))))
  where source_ref is not null;

create or replace function public.assistant_add_tasks(p_key text, p_tasks jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_key_id uuid;
  v_user   uuid;
  t        jsonb;
  v_title  text;
  v_quote  text;
  v_ref    text;
  v_src    text;
  v_prio   text;
  v_due    timestamptz;
  v_id     uuid;
  v_ids    uuid[] := '{}';
  v_skip   int := 0;
  v_pre    text[];
begin
  -- Key check: identical to assistant_summary, with every name schema-qualified.
  if p_key is null or length(p_key) < 32 then
    raise exception 'invalid assistant key' using errcode = '28000';
  end if;
  select id, user_id into v_key_id, v_user
    from public.assistant_keys
   where key_hash = encode(extensions.digest(p_key, 'sha256'), 'hex')
     and revoked_at is null;
  if v_user is null then
    raise exception 'invalid assistant key' using errcode = '28000';
  end if;
  update public.assistant_keys set last_used_at = now() where id = v_key_id;

  if p_tasks is null or jsonb_typeof(p_tasks) <> 'array' then
    raise exception 'p_tasks must be a JSON array' using errcode = '22023';
  end if;
  if jsonb_array_length(p_tasks) > 10 then
    raise exception 'too many tasks in one call (max 10)' using errcode = '22023';
  end if;

  -- Entries that already have tasks, found before anything is inserted so that
  -- several tasks from one NEW entry in this call are all kept.
  select coalesce(array_agg(distinct x.source_ref), '{}') into v_pre
    from public.tasks x
   where x.user_id = v_user
     and x.source_ref in (select e.v->>'source_ref' from jsonb_array_elements(p_tasks) as e(v));

  for t in select * from jsonb_array_elements(p_tasks) loop
    if jsonb_typeof(t) <> 'object' then
      raise exception 'each task must be an object' using errcode = '22023';
    end if;
    v_title := left(btrim(coalesce(t->>'title', '')), 196);
    v_quote := left(btrim(coalesce(t->>'quote', '')), 500);
    v_ref   := t->>'source_ref';
    v_src   := coalesce(t->>'source', 'assistant:sms');
    v_prio  := coalesce(t->>'priority', 'medium');
    if v_title = '' then
      raise exception 'title required' using errcode = '22023';
    end if;
    -- Founder 2026-11-21: everything Queen adds starts with a crown. Done here so
    -- no caller can skip it; never doubled; the CHECK above is the backstop.
    if left(v_title, 1) <> '👑' then
      v_title := '👑 ' || v_title;
    end if;
    -- Two sources only (founder 2026-11-22: Portfolio Commander to-dos into Girl
    -- Planner, not decisions). Each has its own source_ref shape.
    if v_src not in ('assistant:sms', 'assistant:commander') then
      raise exception 'invalid source' using errcode = '22023';
    end if;
    if v_ref is null
       or (v_src = 'assistant:sms' and v_ref !~ '^sms:[0-9a-fA-F-]{36}$')
       or (v_src = 'assistant:commander' and v_ref !~ '^pc:[a-z0-9-]{1,80}$') then
      raise exception 'invalid source_ref' using errcode = '22023';
    end if;
    if v_prio not in ('low', 'medium', 'high') then
      raise exception 'invalid priority' using errcode = '22023';
    end if;
    -- Optional due date, YYYY-MM-DD, stored at local noon like the app does
    -- (src/lib/todayList.ts dateFromInput) so it never slips a day.
    v_due := null;
    if t->>'due_date' is not null then
      if t->>'due_date' !~ '^\d{4}-\d{2}-\d{2}$' then
        raise exception 'invalid due_date' using errcode = '22023';
      end if;
      v_due := ((t->>'due_date')::date + time '12:00') at time zone 'Europe/London';
    end if;

    -- One entry never makes tasks twice, even if the wording differs on a re-run.
    if v_ref = any(v_pre) then
      v_skip := v_skip + 1;
      continue;
    end if;

    insert into public.tasks
      (user_id, title, type, priority, additional_info, thoughts, due_date,
       completed, status, source, source_ref)
    values
      (v_user, v_title, '_none', v_prio, v_quote, '', v_due,
       false, 'active', v_src, v_ref)
    on conflict do nothing
    returning id into v_id;

    if v_id is null then
      v_skip := v_skip + 1;
    else
      v_ids := v_ids || v_id;
    end if;
    v_id := null;
  end loop;

  return jsonb_build_object('added', coalesce(array_length(v_ids, 1), 0),
                            'skipped', v_skip,
                            'ids', to_jsonb(v_ids));
end;
$$;

revoke all on function public.assistant_add_tasks(text, jsonb) from public;
grant execute on function public.assistant_add_tasks(text, jsonb) to anon, authenticated;

notify pgrst, 'reload schema';
