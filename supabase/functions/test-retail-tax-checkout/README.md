# TEST retail tax checkout

This Edge Function authenticates the bearer token itself so it can return CORS responses consistently. Deploy it with JWT gateway verification disabled:

```sh
supabase functions deploy test-retail-tax-checkout --no-verify-jwt
```

The function still requires a confirmed Supabase user, an active platform profile, and exactly one active organization membership before it reads fixtures or runs the TEST preflight.

It never calls a payment provider, prepares a payment, changes a checkout amount, or authorizes production tax collection.
