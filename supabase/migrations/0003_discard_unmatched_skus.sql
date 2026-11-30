-- =============================================================================
-- The Pantry: unmatched SKUs are no longer kept.
--   1. Deletes every supplier_sku row that is not matched to an item (item_id is null).
--      These rows never moved stock (a SKU moves stock only once it has an item and a
--      conversion), so nothing in stock_transaction changes.
--   2. record_delivery no longer adds unseen SKUs to the catalog. Any SKU on the invoice that
--      is not matched is returned once in 'unmatched' (the Unmatched Item Notice) and dropped.
--   3. confirm_sku now also CREATES a SKU that does not exist yet, already matched, because
--      unmatched rows no longer exist to be confirmed. Optional p_pack_description labels it.
-- Run once, in the Supabase SQL editor, after 0001, 0002, seed.sql and apply_mapping_suggestions.sql.
-- To get a deleted SKU back: confirm_sku('<code>', <item_id>, <units per pack>, <price>, 'US Foods', '<pack>').
-- =============================================================================
begin;

delete from public.supplier_sku where item_id is null;

create or replace function public.record_delivery(p_source_file text, p_lines jsonb, p_supplier varchar default 'US Foods')
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare v_sup int; v_rows int := 0; v_unmatched jsonb;
begin
  perform app.require_role('manager');
  perform app.check_source_file(p_source_file);
  select supplier_id into v_sup from public.supplier where supplier_name = p_supplier;
  if v_sup is null then raise exception 'unknown supplier %', p_supplier; end if;
  if app.already_applied(p_source_file) then
    return jsonb_build_object('status', 'already_applied', 'source_file', p_source_file);
  end if;

  drop table if exists pg_temp._del;
  create temp table _del on commit drop as
    select btrim(x.sku) as sku, sum(x.qty) as qty, max(x.unit_cost) as unit_cost
      from jsonb_to_recordset(p_lines) as x(sku text, qty numeric, unit_cost numeric)
     group by btrim(x.sku);
  if exists (select 1 from _del where qty is null or qty < 0) then
    raise exception 'delivery quantities cannot be negative: reverse the import instead';
  end if;

  insert into public.stock_transaction (item_id, user_id, transaction_type, quantity_change, source_file, notes)
  select k.item_id, auth.uid(), 'delivery', round(d.qty * k.units_per_pack, 2), p_source_file,
         'SKU ' || d.sku || ' x ' || d.qty
    from _del d
    join public.supplier_sku k on k.supplier_id = v_sup and k.supplier_sku_code = d.sku
   where k.item_id is not null and d.qty > 0;
  get diagnostics v_rows = row_count;

  update public.supplier_sku k set last_unit_cost = d.unit_cost
    from _del d
   where k.supplier_id = v_sup and k.supplier_sku_code = d.sku and d.unit_cost is not null;

  -- every SKU on the invoice that is not matched: reported once, never stored
  select coalesce(jsonb_agg(d.sku order by d.sku), '[]') into v_unmatched
    from _del d
   where not exists (select 1 from public.supplier_sku k
                      where k.supplier_id = v_sup and k.supplier_sku_code = d.sku and k.item_id is not null);

  return jsonb_build_object('status', 'applied', 'source_file', p_source_file,
                            'transactions', v_rows, 'unmatched', v_unmatched);
end $$;

drop function public.confirm_sku(varchar, integer, numeric, numeric, varchar);
create function public.confirm_sku(p_sku_code varchar, p_item_id integer, p_units_per_pack numeric,
                                   p_last_unit_cost numeric default null, p_supplier varchar default 'US Foods',
                                   p_pack_description varchar default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_sup int;
begin
  perform app.require_role('manager');
  if p_units_per_pack is null or p_units_per_pack <= 0 then raise exception 'units_per_pack must be above zero'; end if;
  select supplier_id into v_sup from public.supplier where supplier_name = p_supplier;
  if v_sup is null then raise exception 'unknown supplier %', p_supplier; end if;
  if not exists (select 1 from public.inventory_item where item_id = p_item_id) then
    raise exception 'item % not found', p_item_id;
  end if;
  insert into public.supplier_sku (supplier_id, supplier_sku_code, item_id, units_per_pack, last_unit_cost, pack_description)
  values (v_sup, btrim(p_sku_code), p_item_id, p_units_per_pack, p_last_unit_cost, p_pack_description)
  on conflict (supplier_id, supplier_sku_code) do update
     set item_id = excluded.item_id, units_per_pack = excluded.units_per_pack,
         last_unit_cost = coalesce(excluded.last_unit_cost, public.supplier_sku.last_unit_cost),
         pack_description = coalesce(excluded.pack_description, public.supplier_sku.pack_description);
end $$;

revoke all on function public.confirm_sku(varchar, integer, numeric, numeric, varchar, varchar) from public, anon;
grant execute on function public.confirm_sku(varchar, integer, numeric, numeric, varchar, varchar) to authenticated;

commit;
