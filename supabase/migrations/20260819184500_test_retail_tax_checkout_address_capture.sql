create or replace function public.create_test_retail_checkout_preflight_v1(
  p_template_order_id uuid,
  p_request_key uuid,
  p_customer_organization_id uuid,
  p_authenticated_user_id uuid,
  p_destination_line1 text,
  p_destination_line2 text,
  p_destination_city text,
  p_destination_region text,
  p_destination_postal_code text,
  p_destination_country_code text
)
returns jsonb
language plpgsql
security invoker
set search_path = public, internal_tax, pg_temp
as $function$
declare
  v_template public.retail_orders%rowtype;
  v_order_id uuid;
  v_order_key text;
  v_existing public.retail_orders%rowtype;
  v_preflight record;
  v_line1 text := btrim(coalesce(p_destination_line1, ''));
  v_line2 text := nullif(btrim(coalesce(p_destination_line2, '')), '');
  v_city text := btrim(coalesce(p_destination_city, ''));
  v_region text := upper(btrim(coalesce(p_destination_region, '')));
  v_postal_code text := btrim(coalesce(p_destination_postal_code, ''));
  v_country_code text := upper(btrim(coalesce(p_destination_country_code, '')));
  v_address jsonb;
begin
  if p_request_key is null then
    raise exception 'A TEST checkout request key is required';
  end if;
  if p_customer_organization_id is null or p_authenticated_user_id is null then
    raise exception 'Authenticated customer context is required';
  end if;

  if v_country_code <> 'US' then
    raise exception 'TEST checkout currently accepts US destination addresses only';
  end if;
  if v_line1 !~ '^[^[:cntrl:]]{2,120}$' then
    raise exception 'A valid destination address line 1 is required';
  end if;
  if v_line2 is not null and v_line2 !~ '^[^[:cntrl:]]{1,120}$' then
    raise exception 'Destination address line 2 is invalid';
  end if;
  if v_city !~ '^[^[:cntrl:]]{2,80}$' then
    raise exception 'A valid destination city is required';
  end if;
  if v_region !~ '^[A-Z]{2}$' then
    raise exception 'A two-letter destination state is required';
  end if;
  if v_postal_code !~ '^[0-9]{5}(-[0-9]{4})?$' then
    raise exception 'A valid US destination ZIP code is required';
  end if;

  select *
  into v_template
  from public.retail_orders
  where id = p_template_order_id
    and environment = 'test'
    and order_status = 'test_ready'
    and not production_authorized
    and not checkout_enabled
    and coalesce((metadata ->> 'test_fixture')::boolean, false)
    and nullif(btrim(metadata ->> 'fixture_name'), '') is not null
    and not (metadata ? 'template_order_id');

  if not found then
    raise exception 'Controlled TEST retail template is not available';
  end if;

  if not exists (
    select 1
    from public.retail_order_lines
    where order_id = v_template.id
      and organization_id = v_template.organization_id
  ) then
    raise exception 'Controlled TEST retail template has no order lines';
  end if;

  v_order_key := 'RETAIL-TEST-UI-' || upper(replace(p_request_key::text, '-', ''));
  v_address := jsonb_strip_nulls(jsonb_build_object(
    'line1', v_line1,
    'line2', v_line2,
    'city', v_city,
    'region', v_region,
    'postal_code', v_postal_code,
    'country_code', v_country_code,
    'capture_mode', 'authenticated_test_checkout',
    'test_only', true
  ));

  select *
  into v_existing
  from public.retail_orders
  where order_key = v_order_key;

  if found then
    if (v_existing.metadata ->> 'authenticated_user_id') is distinct from p_authenticated_user_id::text
       or (v_existing.metadata ->> 'customer_organization_id') is distinct from p_customer_organization_id::text
       or (v_existing.metadata ->> 'template_order_id') is distinct from p_template_order_id::text
       or v_existing.destination_address_snapshot is distinct from v_address then
      raise exception 'TEST checkout request key conflicts with an existing request';
    end if;
    v_order_id := v_existing.id;
  else
    v_order_id := gen_random_uuid();

    insert into public.retail_orders (
      id,
      order_key,
      organization_id,
      seller_organization_id,
      merchant_account_id,
      environment,
      order_status,
      sales_channel,
      marketplace_facilitator,
      marketplace_name,
      currency_code,
      merchandise_subtotal,
      discount_amount,
      shipping_amount,
      order_total_amount,
      destination_address_snapshot,
      checkout_enabled,
      production_authorized,
      metadata
    ) values (
      v_order_id,
      v_order_key,
      v_template.organization_id,
      v_template.seller_organization_id,
      v_template.merchant_account_id,
      'test',
      'test_ready',
      'own_checkout',
      false,
      null,
      v_template.currency_code,
      v_template.merchandise_subtotal,
      v_template.discount_amount,
      v_template.shipping_amount,
      v_template.order_total_amount,
      v_address,
      false,
      false,
      jsonb_build_object(
        'test_fixture', true,
        'fixture_type', 'authenticated_test_checkout_copy',
        'source', 'gridzhelpllc.com/customer/test-tax-checkout',
        'request_key', p_request_key::text,
        'template_order_id', p_template_order_id::text,
        'template_order_key', v_template.order_key,
        'customer_organization_id', p_customer_organization_id::text,
        'authenticated_user_id', p_authenticated_user_id::text,
        'payment_preparation_allowed', false,
        'production_authorized', false,
        'external_call_authorized', false
      )
    );

    insert into public.retail_order_lines (
      id,
      organization_id,
      order_id,
      line_number,
      product_id,
      variant_id,
      tax_classification_id,
      product_name_snapshot,
      variant_name_snapshot,
      sku_snapshot,
      tax_class_code_snapshot,
      quantity,
      unit_price,
      discount_amount,
      metadata
    )
    select
      gen_random_uuid(),
      source_line.organization_id,
      v_order_id,
      source_line.line_number,
      source_line.product_id,
      source_line.variant_id,
      source_line.tax_classification_id,
      source_line.product_name_snapshot,
      source_line.variant_name_snapshot,
      source_line.sku_snapshot,
      source_line.tax_class_code_snapshot,
      source_line.quantity,
      source_line.unit_price,
      source_line.discount_amount,
      source_line.metadata || jsonb_build_object(
        'copied_from_template_order_id', p_template_order_id::text,
        'test_checkout_request_key', p_request_key::text
      )
    from public.retail_order_lines source_line
    where source_line.order_id = v_template.id
      and source_line.organization_id = v_template.organization_id;
  end if;

  select *
  into v_preflight
  from internal_tax.preview_test_retail_checkout_preflight_v1(v_order_id);

  if not found then
    raise exception 'TEST retail tax preflight did not return a result';
  end if;

  return jsonb_build_object(
    'test_order_id', v_order_id,
    'order_key', v_preflight.order_key,
    'template_order_id', p_template_order_id,
    'template_order_key', v_template.order_key,
    'destination_address', v_address,
    'destination_state', v_preflight.destination_state,
    'readiness_state', v_preflight.readiness_state,
    'current_action_required', v_preflight.current_action_required,
    'gate_outcome', v_preflight.gate_outcome,
    'reason_codes', v_preflight.reason_codes,
    'merchandise_subtotal', v_preflight.merchandise_subtotal,
    'diagnostic_taxable_amount', v_preflight.diagnostic_taxable_amount,
    'diagnostic_combined_rate', v_preflight.diagnostic_combined_rate,
    'diagnostic_tax_amount', v_preflight.diagnostic_tax_amount,
    'diagnostic_total_amount', v_preflight.diagnostic_total_amount,
    'collection_authorized', false,
    'checkout_amount_change_authorized', false,
    'payment_preparation_authorized', false,
    'external_call_authorized', false,
    'next_trigger', v_preflight.next_trigger
  );
end;
$function$;

revoke all on function public.create_test_retail_checkout_preflight_v1(
  uuid, uuid, uuid, uuid, text, text, text, text, text, text
) from public, anon, authenticated;

grant execute on function public.create_test_retail_checkout_preflight_v1(
  uuid, uuid, uuid, uuid, text, text, text, text, text, text
) to service_role;

comment on function public.create_test_retail_checkout_preflight_v1(
  uuid, uuid, uuid, uuid, text, text, text, text, text, text
) is 'Creates an idempotent checkout-disabled TEST retail-order copy with a captured US destination address, runs the fail-closed shadow tax preflight, and never authorizes collection, checkout amount changes, payment preparation, or external calls.';
