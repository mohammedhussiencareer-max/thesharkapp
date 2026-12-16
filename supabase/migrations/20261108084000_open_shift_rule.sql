-- An open POS shift now has no close time. The POS can also hold a shift that
-- was opened by mistake, never used and never closed. Such a shift must not
-- receive costs or become the default date of a costing change.
create function app.pos_shift_is_abandoned (
  p_shift_id text,
  p_at timestamptz default 'infinity'::timestamptz
) returns boolean language sql stable security definer
set
  search_path = '' as $$
  select exists (
    select
      1
    from
      app.pos_shifts shift
    where
      shift.id = p_shift_id
      and (shift.is_active or shift.closed_at is null)
      and exists (
        select
          1
        from
          app.pos_shifts newer
        where
          newer.opened_at > shift.opened_at
          and newer.opened_at <= p_at
      )
      and not exists (
        select
          1
        from
          app.pos_orders pos_order
        where
          pos_order.shift_id = shift.id
      )
      and not exists (
        select
          1
        from
          app.pos_shift_transactions tx
        where
          tx.shift_id = shift.id
      )
  );
$$;

comment on function app.pos_shift_is_abandoned (text, timestamptz) is 'Private. True when the shift is still open in the POS, has no order and no transaction, and another shift opened after it, at or before p_at.';

revoke all on function app.pos_shift_is_abandoned (text, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create or replace function app.resolve_shift_id (p_at timestamptz) returns text language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_id text;
begin
  select
    s.id
  into v_id
  from
    app.pos_shifts s
  where
    s.opened_at <= p_at
    and (
      p_at < s.closed_at
      or (
        s.closed_at is null
        and not app.pos_shift_is_abandoned (s.id, p_at)
      )
    )
  order by
    s.opened_at desc,
    s.id desc
  limit
    1;

  if found then
    return v_id;
  end if;

  select
    s.id
  into v_id
  from
    app.pos_shifts s
  where
    s.closed_at is not null
    and s.closed_at <= p_at
  order by
    s.closed_at desc,
    s.opened_at desc,
    s.id desc
  limit
    1;

  return v_id;
end;
$$;

-- Security definer so that the private rule above stays private. The owner
-- check stays the first statement.
create or replace function app.current_shift_start () returns timestamptz language plpgsql stable security definer
set
  search_path = '' as $$
begin
  if coalesce(app.is_owner (), false) is not true then
    raise exception 'insufficient_privilege'
      using errcode = '42501';
  end if;

  return (
    select
      max(ps.opened_at)
    from
      app.pos_shifts ps
    where
      ps.closed_at is null
      and not app.pos_shift_is_abandoned (ps.id)
  );
end;
$$;

comment on function app.current_shift_start () is 'opened_at of the latest open POS shift that is not abandoned, or null when there is none. Owner only.';
