# TEST retail tax checkout

This Edge Function authenticates the bearer token itself so it can return CORS responses consistently. Deploy it with JWT gateway verification disabled:

```sh
supabase functions deploy test-retail-tax-checkout --no-verify-jwt
```

The function still requires a confirmed Supabase user, an active platform profile, and exactly one active organization membership before it reads fixtures or runs the TEST preflight.

On POST, the function sends only the TEST destination address to the free U.S. Census Geocoder from the server. It stores selected state, county, local-place, coordinate, and provenance evidence through the service-role-only recording RPC. New geography evidence always remains pending review.

It never sends card, payment, or cart data to Census. It never calls Paya or a paid tax-calculation provider, prepares a payment, changes a checkout amount, or authorizes production tax collection.
