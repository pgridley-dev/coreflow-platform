import { createClient } from "npm:@supabase/supabase-js@2";

const ALLOWED_ORIGINS = new Set([
  "https://gridzhelpllc.com",
  "https://www.gridzhelpllc.com",
]);

const US_STATES = new Set([
  "AL", "AK", "AZ", "AR", "CA", "CO", "CT", "DE", "FL", "GA", "HI",
  "ID", "IL", "IN", "IA", "KS", "KY", "LA", "ME", "MD", "MA", "MI",
  "MN", "MS", "MO", "MT", "NE", "NV", "NH", "NJ", "NM", "NY", "NC",
  "ND", "OH", "OK", "OR", "PA", "RI", "SC", "SD", "TN", "TX", "UT",
  "VT", "VA", "WA", "WV", "WI", "WY", "DC",
]);

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const CONTROL_PATTERN = /[\x00-\x1F\x7F]/;
const CENSUS_ENDPOINT = "https://geocoding.geo.census.gov/geocoder/geographies/address";

type CensusLookup = {
  outcome: "exact" | "unmatched" | "review_required";
  matchedAddress?: string;
  stateCode?: string;
  stateFips?: string;
  stateName?: string;
  countyFips?: string;
  countyName?: string;
  placeFips?: string | null;
  placeName?: string | null;
  longitude?: number;
  latitude?: number;
};

function respond(origin: string, status: number, body: Record<string, unknown>) {
  return Response.json(body, {
    status,
    headers: {
      "Access-Control-Allow-Origin": origin,
      "Access-Control-Allow-Headers": "authorization, apikey, content-type",
      "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
      "Access-Control-Max-Age": "86400",
      "Vary": "Origin",
      "Cache-Control": "no-store",
    },
  });
}

function serviceKey(): string | null {
  const direct = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (direct) return direct;
  const keys = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (!keys) return null;
  try {
    return JSON.parse(keys).default ?? null;
  } catch {
    return null;
  }
}

function textValue(value: unknown): string {
  return typeof value === "string" ? value.trim() : "";
}

function validText(value: string, minimum: number, maximum: number): boolean {
  return value.length >= minimum && value.length <= maximum && !CONTROL_PATTERN.test(value);
}

function firstRecord(value: unknown): Record<string, unknown> | null {
  return Array.isArray(value) && value.length > 0 && typeof value[0] === "object" && value[0] !== null
    ? value[0] as Record<string, unknown>
    : null;
}

function recordValue(value: unknown): Record<string, unknown> {
  return typeof value === "object" && value !== null ? value as Record<string, unknown> : {};
}

function finiteNumber(value: unknown): number | null {
  const number = Number(value);
  return Number.isFinite(number) ? number : null;
}

async function lookupCensusAddress(address: {
  line1: string;
  city: string;
  region: string;
  postalCode: string;
}): Promise<CensusLookup> {
  const url = new URL(CENSUS_ENDPOINT);
  url.search = new URLSearchParams({
    street: address.line1,
    city: address.city,
    state: address.region,
    zip: address.postalCode,
    benchmark: "Public_AR_Current",
    vintage: "Current_Current",
    format: "json",
  }).toString();

  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 8000);
  let response: Response;
  try {
    response = await fetch(url, {
      method: "GET",
      headers: { "Accept": "application/json" },
      signal: controller.signal,
    });
  } finally {
    clearTimeout(timeout);
  }

  if (!response.ok) throw new Error(`CENSUS_HTTP_${response.status}`);
  const payload = recordValue(await response.json());
  const result = recordValue(payload.result);
  const matches = Array.isArray(result.addressMatches) ? result.addressMatches : [];
  if (matches.length === 0) return { outcome: "unmatched" };
  if (matches.length !== 1) return { outcome: "review_required" };

  const match = recordValue(matches[0]);
  const geographies = recordValue(match.geographies);
  const state = firstRecord(geographies.States);
  const county = firstRecord(geographies.Counties);
  const place = firstRecord(geographies["Incorporated Places"])
    ?? firstRecord(geographies["Census Designated Places"]);
  const coordinates = recordValue(match.coordinates);
  const stateCode = textValue(state?.STUSAB).toUpperCase();
  const stateFips = textValue(state?.STATE || state?.GEOID);
  const countyFips = textValue(county?.COUNTY);
  const placeFips = textValue(place?.PLACE);
  const longitude = finiteNumber(coordinates.x);
  const latitude = finiteNumber(coordinates.y);
  const matchedAddress = textValue(match.matchedAddress);

  const coreEvidenceValid =
    stateCode === address.region &&
    /^[0-9]{2}$/.test(stateFips) &&
    /^[0-9]{3}$/.test(countyFips) &&
    validText(textValue(state?.NAME), 2, 120) &&
    validText(textValue(county?.NAME), 2, 120) &&
    validText(matchedAddress, 5, 240) &&
    longitude !== null && latitude !== null;

  if (!coreEvidenceValid) return { outcome: "review_required" };

  return {
    outcome: "exact",
    matchedAddress,
    stateCode,
    stateFips,
    stateName: textValue(state?.NAME),
    countyFips,
    countyName: textValue(county?.NAME),
    placeFips: /^[0-9]{5}$/.test(placeFips) ? placeFips : null,
    placeName: /^[0-9]{5}$/.test(placeFips) && validText(textValue(place?.NAME), 2, 120)
      ? textValue(place?.NAME)
      : null,
    longitude,
    latitude,
  };
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin") ?? "";
  if (!ALLOWED_ORIGINS.has(origin)) {
    return new Response(JSON.stringify({ ok: false, error: "ORIGIN_NOT_ALLOWED" }), {
      status: 403,
      headers: {
        "content-type": "application/json",
        "cache-control": "no-store",
        "vary": "Origin",
      },
    });
  }
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: respond(origin, 200, {}).headers });
  }
  if (req.method !== "GET" && req.method !== "POST") {
    return respond(origin, 405, { ok: false, error: "METHOD_NOT_ALLOWED" });
  }

  const authHeader = req.headers.get("authorization") ?? "";
  const token = authHeader.startsWith("Bearer ") ? authHeader.slice(7).trim() : "";
  if (!token) return respond(origin, 401, { ok: false, error: "AUTHENTICATION_REQUIRED" });

  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const adminKey = serviceKey();
  if (!supabaseUrl || !adminKey) {
    return respond(origin, 500, { ok: false, error: "SERVER_CONFIGURATION_ERROR" });
  }

  const admin = createClient(supabaseUrl, adminKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: userError } = await admin.auth.getUser(token);
  const user = userData.user;
  if (userError || !user || !user.email_confirmed_at) {
    return respond(origin, 401, { ok: false, error: "CONFIRMED_IDENTITY_REQUIRED" });
  }

  const { data: profile, error: profileError } = await admin
    .from("platform_user_profiles")
    .select("id, profile_status")
    .eq("user_id", user.id)
    .eq("profile_status", "active")
    .maybeSingle();
  if (profileError || !profile) {
    return respond(origin, 403, { ok: false, error: "ACTIVE_CUSTOMER_AUTHORIZATION_REQUIRED" });
  }

  const { data: memberships, error: membershipError } = await admin
    .from("organization_memberships")
    .select("organization_id")
    .eq("user_profile_id", profile.id)
    .eq("membership_status", "active");
  if (membershipError || !memberships || memberships.length !== 1) {
    return respond(origin, 403, { ok: false, error: "UNAMBIGUOUS_ACTIVE_MEMBERSHIP_REQUIRED" });
  }
  const organizationId = memberships[0].organization_id;

  if (req.method === "GET") {
    const { data: orders, error: orderError } = await admin
      .from("retail_orders")
      .select("id,order_key,currency_code,merchandise_subtotal,order_total_amount,metadata")
      .eq("environment", "test")
      .eq("order_status", "test_ready")
      .eq("checkout_enabled", false)
      .eq("production_authorized", false)
      .order("order_key", { ascending: true });
    if (orderError) {
      console.error("test template lookup failed", { code: orderError.code, message: orderError.message });
      return respond(origin, 500, { ok: false, error: "TEST_TEMPLATES_UNAVAILABLE" });
    }

    const controlledOrders = (orders ?? []).filter((order) =>
      order.metadata?.test_fixture === true &&
      typeof order.metadata?.fixture_name === "string" &&
      order.metadata.fixture_name.trim().length > 0 &&
      !order.metadata?.template_order_id
    );
    const orderIds = controlledOrders.map((order) => order.id);
    let lines: Array<Record<string, unknown>> = [];
    if (orderIds.length > 0) {
      const { data: lineData, error: lineError } = await admin
        .from("retail_order_lines")
        .select("order_id,line_number,product_name_snapshot,variant_name_snapshot,sku_snapshot,quantity,line_subtotal")
        .in("order_id", orderIds)
        .order("line_number", { ascending: true });
      if (lineError) {
        console.error("test template line lookup failed", { code: lineError.code, message: lineError.message });
        return respond(origin, 500, { ok: false, error: "TEST_TEMPLATES_UNAVAILABLE" });
      }
      lines = lineData ?? [];
    }

    const templates = controlledOrders.map((order) => ({
      id: order.id,
      order_key: order.order_key,
      fixture_name: order.metadata.fixture_name,
      currency_code: order.currency_code,
      merchandise_subtotal: order.merchandise_subtotal,
      order_total_amount: order.order_total_amount,
      items: lines
        .filter((line) => line.order_id === order.id)
        .map((line) => ({
          product_name: line.product_name_snapshot,
          variant_name: line.variant_name_snapshot,
          sku: line.sku_snapshot,
          quantity: line.quantity,
          line_subtotal: line.line_subtotal,
        })),
    }));

    return respond(origin, 200, {
      ok: true,
      environment: "test",
      templates,
      payment_provider_called: false,
      production_authorized: false,
    });
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return respond(origin, 400, { ok: false, error: "INVALID_JSON" });
  }

  const templateOrderId = textValue(body.template_order_id);
  const requestKey = textValue(body.request_key);
  const line1 = textValue(body.destination_line1);
  const line2 = textValue(body.destination_line2);
  const city = textValue(body.destination_city);
  const region = textValue(body.destination_region).toUpperCase();
  const postalCode = textValue(body.destination_postal_code);
  const countryCode = textValue(body.destination_country_code).toUpperCase();

  if (!UUID_PATTERN.test(templateOrderId) || !UUID_PATTERN.test(requestKey)) {
    return respond(origin, 400, { ok: false, error: "VALID_TEST_REQUEST_REQUIRED" });
  }
  if (!validText(line1, 2, 120) || (line2 && !validText(line2, 1, 120))) {
    return respond(origin, 400, { ok: false, error: "VALID_DESTINATION_STREET_REQUIRED" });
  }
  if (!validText(city, 2, 80)) {
    return respond(origin, 400, { ok: false, error: "VALID_DESTINATION_CITY_REQUIRED" });
  }
  if (!US_STATES.has(region)) {
    return respond(origin, 400, { ok: false, error: "VALID_DESTINATION_STATE_REQUIRED" });
  }
  if (!/^[0-9]{5}(-[0-9]{4})?$/.test(postalCode) || countryCode !== "US") {
    return respond(origin, 400, { ok: false, error: "VALID_US_DESTINATION_REQUIRED" });
  }

  const { data: result, error: preflightError } = await admin.rpc(
    "create_test_retail_checkout_preflight_v1",
    {
      p_template_order_id: templateOrderId,
      p_request_key: requestKey,
      p_customer_organization_id: organizationId,
      p_authenticated_user_id: user.id,
      p_destination_line1: line1,
      p_destination_line2: line2 || null,
      p_destination_city: city,
      p_destination_region: region,
      p_destination_postal_code: postalCode,
      p_destination_country_code: countryCode,
    },
  );
  if (preflightError || !result) {
    console.error("test retail tax preflight rejected", {
      code: preflightError?.code,
      message: preflightError?.message,
    });
    return respond(origin, 409, { ok: false, error: "TEST_PREFLIGHT_REJECTED" });
  }

  let censusLookupPerformed = false;
  let addressResolution: Record<string, unknown> = {
    lookup_status: "lookup_failed",
    approval_status: "not_recorded",
    jurisdictions: [],
    collection_authorized: false,
    production_authorized: false,
  };
  let finalPreflight = result;

  try {
    const census = await lookupCensusAddress({ line1, city, region, postalCode });
    censusLookupPerformed = true;
    const { data: recorded, error: recordError } = await admin.rpc(
      "record_test_census_address_resolution_v1",
      {
        p_order_id: result.test_order_id,
        p_customer_organization_id: organizationId,
        p_authenticated_user_id: user.id,
        p_lookup_outcome: census.outcome,
        p_matched_address: census.matchedAddress ?? null,
        p_matched_state_code: census.stateCode ?? null,
        p_state_fips: census.stateFips ?? null,
        p_state_name: census.stateName ?? null,
        p_county_fips: census.countyFips ?? null,
        p_county_name: census.countyName ?? null,
        p_place_fips: census.placeFips ?? null,
        p_place_name: census.placeName ?? null,
        p_longitude: census.longitude ?? null,
        p_latitude: census.latitude ?? null,
        p_census_query_reference: "benchmark=Public_AR_Current;vintage=Current_Current",
      },
    );
    if (recordError || !recorded) {
      console.error("TEST Census evidence record failed", {
        code: recordError?.code,
        message: recordError?.message,
      });
    } else {
      addressResolution = recorded.address_resolution ?? addressResolution;
      finalPreflight = recorded.preflight ?? result;
    }
  } catch (error) {
    console.error("TEST Census lookup failed", {
      message: error instanceof Error ? error.message : "UNKNOWN_LOOKUP_ERROR",
    });
  }

  return respond(origin, 200, {
    ok: true,
    environment: "test",
    preflight: finalPreflight,
    address_resolution: addressResolution,
    census_geocoder_called: censusLookupPerformed,
    payment_provider_called: false,
    production_authorized: false,
  });
});
