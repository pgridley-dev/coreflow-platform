create or replace function public.record_test_census_address_resolution_v1(
  p_order_id uuid,
  p_customer_organization_id uuid,
  p_authenticated_user_id uuid,
  p_lookup_outcome text,
  p_matched_address text default null,
  p_matched_state_code text default null,
  p_state_fips text default null,
  p_state_name text default null,
  p_county_fips text default null,
  p_county_name text default null,
  p_place_fips text default null,
  p_place_name text default null,
  p_longitude numeric default null,
  p_latitude numeric default null,
  p_census_query_reference text default 'benchmark=Public_AR_Current;vintage=Current_Current'
)
returns jsonb
language plpgsql
set search_path to 'public', 'internal_tax', 'extensions', 'pg_temp'
as $function$
declare
  v_order public.retail_orders%rowtype;
  v_resolution public.tax_address_resolutions%rowtype;
  v_geocoder_source public.tax_source_versions%rowtype;
  v_boundary_source public.tax_source_versions%rowtype;
  v_outcome text := lower(btrim(coalesce(p_lookup_outcome, '')));
  v_matched_address text := nullif(btrim(coalesce(p_matched_address, '')), '');
  v_matched_state_code text := upper(nullif(btrim(coalesce(p_matched_state_code, '')), ''));
  v_state_fips text := nullif(btrim(coalesce(p_state_fips, '')), '');
  v_state_name text := nullif(btrim(coalesce(p_state_name, '')), '');
  v_county_fips text := nullif(btrim(coalesce(p_county_fips, '')), '');
  v_county_name text := nullif(btrim(coalesce(p_county_name, '')), '');
  v_place_fips text := nullif(btrim(coalesce(p_place_fips, '')), '');
  v_place_name text := nullif(btrim(coalesce(p_place_name, '')), '');
  v_normalized jsonb;
  v_evidence jsonb;
  v_preflight record;
  v_jurisdictions jsonb;
begin
  if p_order_id is null or p_customer_organization_id is null or p_authenticated_user_id is null then
    raise exception 'Authenticated TEST address context is required';
  end if;

  if v_outcome not in ('exact', 'unmatched', 'review_required') then
    raise exception 'Unsupported Census lookup outcome';
  end if;

  select *
  into v_order
  from public.retail_orders ro
  where ro.id = p_order_id
    and ro.environment = 'test'
    and ro.order_status = 'test_ready'
    and ro.checkout_enabled = false
    and ro.production_authorized = false
    and coalesce((ro.metadata ->> 'test_fixture')::boolean, false)
    and ro.metadata ->> 'fixture_type' = 'authenticated_test_checkout_copy'
    and ro.metadata ->> 'customer_organization_id' = p_customer_organization_id::text
    and ro.metadata ->> 'authenticated_user_id' = p_authenticated_user_id::text;

  if not found then
    raise exception 'Controlled authenticated TEST order is not available';
  end if;

  if upper(coalesce(v_order.destination_address_snapshot ->> 'country_code', '')) <> 'US'
     or coalesce((v_order.destination_address_snapshot ->> 'test_only')::boolean, false) = false then
    raise exception 'Only a captured TEST US destination may be resolved';
  end if;

  select *
  into v_geocoder_source
  from public.tax_source_versions
  where source_key = 'TAX-SOURCE-CENSUS-GEOCODER-20260818'
    and review_status = 'approved'
    and automated_ingestion_approved;

  select *
  into v_boundary_source
  from public.tax_source_versions
  where source_key = 'TAX-SOURCE-CENSUS-TIGER-2025'
    and review_status = 'approved'
    and automated_ingestion_approved;

  if v_geocoder_source.id is null or v_boundary_source.id is null then
    raise exception 'Approved TEST geography sources are unavailable';
  end if;

  if v_outcome = 'exact' then
    if v_matched_address is null or length(v_matched_address) > 240
       or v_matched_state_code !~ '^[A-Z]{2}$'
       or v_state_fips !~ '^[0-9]{2}$'
       or v_state_name is null
       or v_county_fips !~ '^[0-9]{3}$'
       or v_county_name is null
       or (v_place_fips is not null and v_place_fips !~ '^[0-9]{5}$')
       or (v_place_fips is null) <> (v_place_name is null)
       or p_longitude is null or p_longitude not between -180 and 180
       or p_latitude is null or p_latitude not between -90 and 90 then
      raise exception 'Exact Census evidence is incomplete or invalid';
    end if;

    if v_matched_state_code <> upper(v_order.destination_address_snapshot ->> 'region') then
      raise exception 'Matched Census state conflicts with captured destination state';
    end if;
  end if;

  select *
  into v_resolution
  from public.tax_address_resolutions ar
  where ar.organization_id = v_order.organization_id
    and ar.retail_order_id = v_order.id;

  if not found then
    v_normalized := case
      when v_outcome = 'exact' then
        v_order.destination_address_snapshot || jsonb_build_object(
          'matched_address', v_matched_address,
          'region', v_matched_state_code
        )
      else v_order.destination_address_snapshot
    end;

    v_evidence := jsonb_strip_nulls(jsonb_build_object(
      'matched_address', v_matched_address,
      'coordinates', case when p_longitude is not null and p_latitude is not null
        then jsonb_build_object('longitude', p_longitude, 'latitude', p_latitude) end,
      'state', case when v_state_fips is not null then jsonb_build_object(
        'code', v_matched_state_code,
        'fips', v_state_fips,
        'geoid', v_state_fips,
        'name', v_state_name
      ) end,
      'county', case when v_county_fips is not null then jsonb_build_object(
        'fips', v_county_fips,
        'geoid', v_state_fips || v_county_fips,
        'name', v_county_name
      ) end,
      'place', case when v_place_fips is not null then jsonb_build_object(
        'fips', v_place_fips,
        'geoid', v_state_fips || v_place_fips,
        'name', v_place_name
      ) end
    ));

    insert into public.tax_address_resolutions (
      resolution_key,
      organization_id,
      retail_order_id,
      environment,
      input_address_snapshot,
      normalized_address_snapshot,
      input_sha256,
      provider_mode,
      match_status,
      confidence_level,
      source_version_id,
      source_query_reference,
      response_evidence,
      resolved_at,
      approval_status,
      production_authorized,
      metadata
    ) values (
      'ADDRESS-' || v_order.order_key,
      v_order.organization_id,
      v_order.id,
      'test',
      v_order.destination_address_snapshot,
      v_normalized,
      encode(digest(v_order.destination_address_snapshot::text, 'sha256'), 'hex'),
      'CENSUS_GEOCODER',
      v_outcome,
      case when v_outcome = 'exact' then 'high' else 'unverified' end,
      v_geocoder_source.id,
      left(coalesce(nullif(btrim(p_census_query_reference), ''), 'benchmark=Public_AR_Current;vintage=Current_Current'), 500),
      v_evidence,
      now(),
      'pending_review',
      false,
      jsonb_build_object(
        'test_fixture', true,
        'capture_mode', 'authenticated_test_checkout',
        'census_test_lookup_performed', true,
        'automated_ingestion_source_approved', true,
        'review_required', true,
        'taxability_approval', false,
        'collection_authorized', false,
        'production_authorized', false
      )
    )
    returning * into v_resolution;

    if v_outcome = 'exact' then
      insert into public.tax_address_jurisdiction_assignments (
        organization_id, address_resolution_id, environment, jurisdiction_level,
        country_code, state_code, jurisdiction_name, census_geoid,
        fips_state_code, fips_county_code, fips_place_code,
        confidence_level, assignment_status, source_version_id,
        boundary_source_version_id, collection_authorized, metadata
      ) values
      (
        v_order.organization_id, v_resolution.id, 'test', 'state',
        'US', v_matched_state_code, v_state_name, v_state_fips,
        v_state_fips, null, null,
        'high', 'pending_review', v_geocoder_source.id,
        v_boundary_source.id, false,
        jsonb_build_object('role', 'destination_state', 'test_fixture', true, 'review_required', true, 'collection_authorized', false, 'production_authorized', false)
      ),
      (
        v_order.organization_id, v_resolution.id, 'test', 'county',
        'US', v_matched_state_code, v_county_name, v_state_fips || v_county_fips,
        v_state_fips, v_county_fips, null,
        'high', 'pending_review', v_geocoder_source.id,
        v_boundary_source.id, false,
        jsonb_build_object('role', 'destination_county', 'test_fixture', true, 'review_required', true, 'collection_authorized', false, 'production_authorized', false)
      );

      if v_place_fips is not null then
        insert into public.tax_address_jurisdiction_assignments (
          organization_id, address_resolution_id, environment, jurisdiction_level,
          country_code, state_code, jurisdiction_name, census_geoid,
          fips_state_code, fips_county_code, fips_place_code,
          confidence_level, assignment_status, source_version_id,
          boundary_source_version_id, collection_authorized, metadata
        ) values (
          v_order.organization_id, v_resolution.id, 'test', 'place',
          'US', v_matched_state_code, v_place_name, v_state_fips || v_place_fips,
          v_state_fips, null, v_place_fips,
          'high', 'pending_review', v_geocoder_source.id,
          v_boundary_source.id, false,
          jsonb_build_object('role', 'destination_place', 'test_fixture', true, 'review_required', true, 'collection_authorized', false, 'production_authorized', false)
        );
      end if;
    end if;

    update public.retail_orders
    set metadata = metadata || jsonb_build_object(
      'census_test_lookup_performed', true,
      'address_resolution_id', v_resolution.id::text,
      'address_resolution_approval_status', 'pending_review',
      'external_tax_or_payment_provider_authorized', false,
      'production_authorized', false
    )
    where id = v_order.id;
  elsif v_resolution.input_sha256 <> encode(digest(v_order.destination_address_snapshot::text, 'sha256'), 'hex') then
    raise exception 'Existing TEST address evidence conflicts with the captured destination';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'level', a.jurisdiction_level,
    'name', a.jurisdiction_name,
    'state_code', a.state_code,
    'geoid', a.census_geoid,
    'status', a.assignment_status
  ) order by case a.jurisdiction_level when 'state' then 1 when 'county' then 2 when 'place' then 3 else 4 end), '[]'::jsonb)
  into v_jurisdictions
  from public.tax_address_jurisdiction_assignments a
  where a.address_resolution_id = v_resolution.id
    and a.organization_id = v_order.organization_id;

  select *
  into v_preflight
  from internal_tax.preview_test_retail_checkout_preflight_v1(v_order.id);

  if not found then
    raise exception 'TEST retail tax preflight did not return a result';
  end if;

  return jsonb_build_object(
    'address_resolution', jsonb_build_object(
      'id', v_resolution.id,
      'provider', v_resolution.provider_mode,
      'lookup_status', v_resolution.match_status,
      'confidence', v_resolution.confidence_level,
      'approval_status', v_resolution.approval_status,
      'matched_address', v_resolution.response_evidence ->> 'matched_address',
      'jurisdictions', v_jurisdictions,
      'collection_authorized', false,
      'production_authorized', false
    ),
    'preflight', jsonb_build_object(
      'test_order_id', v_order.id,
      'order_key', v_preflight.order_key,
      'destination_address', v_order.destination_address_snapshot,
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
    )
  );
end;
$function$;

revoke all on function public.record_test_census_address_resolution_v1(
  uuid, uuid, uuid, text, text, text, text, text, text, text, text, text, numeric, numeric, text
) from public, anon, authenticated;

grant execute on function public.record_test_census_address_resolution_v1(
  uuid, uuid, uuid, text, text, text, text, text, text, text, text, text, numeric, numeric, text
) to service_role;

comment on function public.record_test_census_address_resolution_v1(
  uuid, uuid, uuid, text, text, text, text, text, text, text, text, text, numeric, numeric, text
) is 'Records selected U.S. Census geography evidence for an authenticated checkout-disabled TEST order. Every new result remains pending review; tax collection, checkout changes, payment preparation, and production authorization remain false.';
