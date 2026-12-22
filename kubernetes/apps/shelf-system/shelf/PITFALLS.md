# Shelf.nu deployment — pitfalls, rationale & non-obvious config

Everything here was discovered the hard way while self-hosting **Shelf.nu**
(AGPL, `ghcr.io/shelf-nu/shelf.nu`) against a **trimmed Supabase** stack, wired
to **Pocket-ID** for OIDC. Read this before touching the manifests — most of the
env values look arbitrary but each one fixes a specific failure.

---

## ⭐ Post-install — required manual SQL

The manifests bring the stack up, but a working single-user install needs a few
**one-time SQL statements** that no env or manifest can express (all confirmed
working). Run them against the **`shelf`** database after your first successful
Pocket-ID login. Replace `<email>` with your Pocket-ID email throughout.

```sql
-- 1) Escape "No workspace assigned" (/sso-pending-assignment).
--    Every OIDC user is created with sso=true, which hides their personal
--    workspace. No env toggle exists. Re-run for each new SSO user. (§8)
UPDATE public."User" SET sso = false WHERE email = '<email>';

-- 2) Grant super-admin so /admin-dashboard is reachable — needed to generate
--    blank/unclaimed QR codes for printing. Nothing in env grants it. (§10)
INSERT INTO "Role" (id, name, "createdAt", "updatedAt")
VALUES (gen_random_uuid()::text, 'ADMIN', now(), now())
ON CONFLICT (name) DO NOTHING;
INSERT INTO "_RoleToUser" ("A", "B")
SELECT r.id, u.id FROM "Role" r, "User" u
WHERE r.name = 'ADMIN' AND u.email = '<email>'
ON CONFLICT DO NOTHING;

-- 3) Unlock "hide Shelf branding on labels". ENABLE_PREMIUM_FEATURES=false does
--    NOT cover this one gate; assigning the Plus tier satisfies it for personal
--    workspaces and keeps the UI toggle working. FK-safe, no billing. (§4.1)
UPDATE public."User" SET "tierId" = 'tier_1' WHERE email = '<email>';
```

After **(2)**, log out and back in for the `ADMIN` role to take effect.

**Storage buckets — also required (§3.2).** Shelf expects three buckets to
pre-exist and never creates them; image upload 400s with "Bucket not found" until
they do. They're app-level rows in `storage.buckets` (a table that only exists
after storage-api migrates), so they can't live in a manifest. Run against the
**`shelf`** DB (the schema `GRANT`s they rely on are applied by `_postgresql.yaml`
at initdb):

```sql
INSERT INTO storage.buckets (id, name, public) VALUES
  ('assets',           'assets',           false),  -- 72h signed URLs (private)
  ('profile-pictures', 'profile-pictures', true),   -- getPublicUrl
  ('files',            'files',            true)     -- PUBLIC_BUCKET, getPublicUrl
ON CONFLICT (id) DO NOTHING;
```

**SSO account linking — required for accounts that predate the SAML bridge.**
Run after the `shelf-sso` pod has started once (its init container registers the
SSO provider). Both are idempotent (§5.4):

```sql
-- 4) Link existing users to the SAML provider. The NameID SATOSA sends is the
--    Pocket-ID `sub`, which is also the provider_id of the old keycloak
--    identity, so seed an 'sso:<provider>' identity with the same subject.
INSERT INTO auth.identities (user_id, provider_id, provider, identity_data, last_sign_in_at, created_at, updated_at)
SELECT i.user_id, i.provider_id, 'sso:' || d.sso_provider_id,
       jsonb_build_object('sub', i.provider_id, 'email', u.email, 'email_verified', true),
       now(), now(), now()
FROM auth.identities i
JOIN auth.users u ON u.id = i.user_id
JOIN auth.sso_domains d ON lower(d.domain) = lower(split_part(u.email, '@', 2))
WHERE i.provider = 'keycloak'
ON CONFLICT DO NOTHING;

-- 5) Shelf refuses SSO onto a non-SSO account first created by email/password.
UPDATE auth.users u
SET raw_app_meta_data = jsonb_set(u.raw_app_meta_data, '{provider}', to_jsonb('sso:' || d.sso_provider_id::text))
FROM auth.sso_domains d
WHERE lower(d.domain) = lower(split_part(u.email, '@', 2))
  AND u.raw_app_meta_data->>'provider' = 'email'
  AND u.is_sso_user = false;
```

Users who never logged in via the old keycloak flow have no identity to copy;
for them seed one manually with `provider_id` = their Pocket-ID user ID.

Pocket-ID's standard `given_name` / `family_name` claims are mapped by SATOSA;
the old `firstname` / `lastname` **custom claims** in Pocket-ID are no longer
needed.

Situational one-offs (schema resets, re-provisioning) live in §9.

---

## Source references (pinned commits — `file:line` refs below are relative to these)

Links point at the exact commit read, so line numbers stay valid. `supabase/auth`
and `supabase/storage` are pinned to the **release tags matching the deployed
image versions** (`helmrelease.yaml`); `Shelf-nu/shelf.nu` tracks `:latest`, so
it's pinned to the `main` commit read during this work.

| Component | Version / image | Reference commit |
| --------- | --------------- | ---------------- |
| GoTrue (`supabase/auth`) | `v2.193.1` | [`6b7b8e6`](https://github.com/supabase/auth/tree/6b7b8e6033c988905fa56e5534b0112ad193aba3) |
| storage-api (`supabase/storage`) | `v1.67.13` | [`67a3fc6`](https://github.com/supabase/storage/tree/67a3fc6195cb04bc7322bfb5fee07fdae3555bb2) |
| Shelf (`Shelf-nu/shelf.nu`) | `:latest` (main) | [`b5c36a8`](https://github.com/Shelf-nu/shelf.nu/tree/b5c36a862078830d1eb3ffc4272dcea1a4752bd9) |
| `rs/cors` (bundled by GoTrue) | `v1.11.0` | [`4c32059`](https://github.com/rs/cors/tree/4c32059b2756926619f6bf70281b91be7b5dddb2) |
| `gobuffalo/pop` (bundled by GoTrue) | `v6.1.1` | [`71505e8`](https://github.com/gobuffalo/pop/tree/71505e87de051f45b7097ee8b0f6127d6686d441) |
| GoTrue — SAML (§5) | `v2.197.0` | [`4eee58f`](https://github.com/supabase/auth/tree/4eee58f296d9698a1c2c0ae14d7a0b379c7622d3) |
| Shelf — SSO (§5) | `:latest` (main) | [`3dd2975`](https://github.com/Shelf-nu/shelf.nu/tree/3dd2975f7556fdcf65d74252a451285a6a62445a) |
| SATOSA (§5) | `8.6.0` | [`f6c8994`](https://github.com/IdentityPython/SATOSA/tree/f6c8994554689f824ab6d47a8f4c2b4cabf2dd32) |

Key files referenced below (deep-links to the pinned commits):

<!-- markdownlint-disable MD013 -->
- GoTrue: [`internal/api/external.go`](https://github.com/supabase/auth/blob/6b7b8e6033c988905fa56e5534b0112ad193aba3/internal/api/external.go) ·
  [`internal/api/provider/keycloak.go`](https://github.com/supabase/auth/blob/6b7b8e6033c988905fa56e5534b0112ad193aba3/internal/api/provider/keycloak.go) ·
  [`internal/utilities/url_validator.go`](https://github.com/supabase/auth/blob/6b7b8e6033c988905fa56e5534b0112ad193aba3/internal/utilities/url_validator.go) ·
  [`internal/storage/dial.go`](https://github.com/supabase/auth/blob/6b7b8e6033c988905fa56e5534b0112ad193aba3/internal/storage/dial.go) ·
  [`hack/init_postgres.sql`](https://github.com/supabase/auth/blob/6b7b8e6033c988905fa56e5534b0112ad193aba3/hack/init_postgres.sql) ·
  [`internal/api/api.go`](https://github.com/supabase/auth/blob/6b7b8e6033c988905fa56e5534b0112ad193aba3/internal/api/api.go)
- storage-api: [`src/config.ts`](https://github.com/supabase/storage/blob/67a3fc6195cb04bc7322bfb5fee07fdae3555bb2/src/config.ts) ·
  [`src/internal/database/pg-connection.ts`](https://github.com/supabase/storage/blob/67a3fc6195cb04bc7322bfb5fee07fdae3555bb2/src/internal/database/pg-connection.ts)
- Shelf: [`apps/webapp/app/modules/user/service.server.ts`](https://github.com/Shelf-nu/shelf.nu/blob/b5c36a862078830d1eb3ffc4272dcea1a4752bd9/apps/webapp/app/modules/user/service.server.ts) ·
  [`apps/webapp/app/routes/_auth+/oauth.callback.tsx`](https://github.com/Shelf-nu/shelf.nu/blob/b5c36a862078830d1eb3ffc4272dcea1a4752bd9/apps/webapp/app/routes/_auth+/oauth.callback.tsx) ·
  [`apps/webapp/app/utils/auth.ts`](https://github.com/Shelf-nu/shelf.nu/blob/b5c36a862078830d1eb3ffc4272dcea1a4752bd9/apps/webapp/app/utils/auth.ts) ·
  [`apps/webapp/app/utils/subscription.server.ts`](https://github.com/Shelf-nu/shelf.nu/blob/b5c36a862078830d1eb3ffc4272dcea1a4752bd9/apps/webapp/app/utils/subscription.server.ts) ·
  [`apps/webapp/app/routes/qr+/_public+/$qrId.tsx`](https://github.com/Shelf-nu/shelf.nu/blob/b5c36a862078830d1eb3ffc4272dcea1a4752bd9/apps/webapp/app/routes/qr+/_public+/$qrId.tsx) ·
  [`apps/webapp/app/modules/qr/service.server.ts`](https://github.com/Shelf-nu/shelf.nu/blob/b5c36a862078830d1eb3ffc4272dcea1a4752bd9/apps/webapp/app/modules/qr/service.server.ts) ·
  [`apps/webapp/app/utils/roles.server.ts`](https://github.com/Shelf-nu/shelf.nu/blob/b5c36a862078830d1eb3ffc4272dcea1a4752bd9/apps/webapp/app/utils/roles.server.ts)
<!-- markdownlint-enable MD013 -->

---

## 1. Why this architecture at all

- **Shelf is hard-coupled to Supabase**, not just Postgres. Verified in source:
  it uses Prisma for the DB **and** `getSupabaseAdmin().auth.admin.*` (GoTrue)
  for every auth op **and** `.storage.from(bucket)` (storage-api) for every
  image. Plain Postgres is *not* enough — GoTrue and storage-api must run too.
- We run the **minimum** Supabase: Postgres + GoTrue + storage-api. Dropped
  Kong, Studio, Realtime, PostgREST, imgproxy.
- **No Kong**: its only job is path-routing `/auth/v1/*`→GoTrue and
  `/storage/v1/*`→storage-api. Replaced by the `supabase` HTTPRoute with
  `URLRewrite` (ReplacePrefixMatch `/`). The anon/service keys are JWTs that
  GoTrue/storage verify themselves, so Kong's apikey handling isn't needed.
- **No Redis / Dragonfly**: none of Shelf, GoTrue, or storage-api use Redis
  (checked deps). storage-api sets its own per-connection search_path and has no
  cache dependency.
- **Two hostnames**: `shelf.$ROOT_DOMAIN` (the app/PWA) and
  `shelf-supabase.$ROOT_DOMAIN` (the Supabase gateway). Shelf's client builds
  `${SUPABASE_URL}/auth/v1/...` and `/storage/v1/...`, and public asset URLs live
  under it, so it must be its own host.

---

## 2. Database wiring

### 2.1 DB URL is composed at runtime, not from the CNPG `uri` key

The CNPG `-app` secret's `uri`/`dbname` point at the cluster's **default** `app`
database, but our tables live in the **`shelf`** database (created by the
`Database` CR). So every container builds its own URL from the discrete
`PG*` env (`shelf-db-app` host/port/username/password) in a `/bin/sh -c`
wrapper, hardcoding `/shelf` — the same pattern as `ai/honcho`. Do **not**
switch these to the `uri` key; you'll silently connect to the wrong database.

### 2.2 Supabase roles + schemas must be pre-created (`_postgresql.yaml`)

GoTrue and storage-api assume a Supabase-shaped Postgres. `postInitApplicationSQL`
(runs once, as superuser, at initdb) creates:

- roles `anon`, `authenticated`, `service_role`, `authenticator`,
  `supabase_auth_admin`, `supabase_storage_admin`, granted to `app`.
- schemas `auth` and `storage` **`AUTHORIZATION app`**. GoTrue creates *tables*
  in `auth` but never the schema itself; without it, GoTrue crashes on migration
  00 with `schema "auth" does not exist`.
- extensions `pgcrypto`, `uuid-ossp`, `pg_trgm` (via the `Database` CR).

`postInitApplicationSQL` only runs on a **fresh** cluster. On an already-created
DB you must run the role/schema SQL by hand.

### 2.3 GoTrue runtime search_path — the `?search_path=auth` on its URL

GoTrue migrations qualify DDL with the namespace (`auth.flow_state` etc.), but
its **runtime** `pop` queries are *unqualified* and rely on the connecting
role's default search_path being `auth` (upstream `hack/init_postgres.sql`:
`ALTER USER supabase_auth_admin SET search_path = 'auth'`). `dial.go` does **not**
derive search_path from `GOTRUE_DB_NAMESPACE` (that only qualifies migrations).
We connect as the shared `app` role (search_path `public`), so runtime queries
failed with `relation "flow_state" does not exist`.
Fix: append `?search_path=auth` to `GOTRUE_DB_DATABASE_URL`. `pop` forwards the
URL query into the DSN and lib/pq passes `search_path` as a backend runtime
param — scoped to GoTrue's connections only. `GOTRUE_DB_NAMESPACE=auth` is still
needed for the migration DDL qualification.

- **storage-api** is unaffected: it sets its own per-connection search_path
  (`['storage','public','extensions']`) in `pg-connection.ts`.
- **Shelf/Prisma** is unaffected: Prisma fully schema-qualifies.

### 2.4 Toggling search_path moved GoTrue's migration-tracking table

`pop` keeps its `schema_migrations` tracker in the first schema on the path.
Runs before `?search_path=auth` recorded it in `public.schema_migrations`;
after, `pop` looked at (empty) `auth.schema_migrations` and replayed all
migrations over a half-populated `auth`, dying on `oauth_clients`
(`column "client_id" does not exist` — a later migration deliberately drops
`client_id`). Fix on the live DB was `DROP SCHEMA auth CASCADE; CREATE SCHEMA
auth AUTHORIZATION app;` then let GoTrue migrate fresh. Only relevant if you
flip search_path on an existing install.

---

## 3. Storage-api (file backend)

- `STORAGE_S3_BUCKET: shelf` — **required even for the `file` backend.** The path
  is `FILE_STORAGE_BACKEND_PATH/STORAGE_S3_BUCKET/...`; without it the TUS init
  `mkdir`s `/var/lib/storage/undefined` and the process aborts.
- `FILE_STORAGE_BACKEND_PATH: /var/lib/storage` — the kopiur-backed PVC mount.
- `DB_INSTALL_ROLES: "false"` — roles are pre-created by initdb (§2.2). **Side
  effect:** it also skips the migration that grants those roles access to the
  `storage` schema — see §3.2.
- `POSTGREST_URL: ""` — we don't run PostgREST; storage-api talks to Postgres
  directly.
- `TENANT_ID` / `REGION` — arbitrary single-tenant identifiers.

### 3.1 Storage schema grants + buckets are not automatic

storage-api connects as `app` but runs each request under the JWT's role via
`SET ROLE` — for Shelf's uploads that's **`service_role`** (Shelf uses the service
key / `getSupabaseAdmin()`). With `DB_INSTALL_ROLES=false`, storage-api never
grants the Supabase roles `USAGE`/table privileges on the `storage` schema, so the
first `SELECT … FROM storage.buckets` fails with `permission denied for schema
storage` (SQLSTATE `42501`) → the upload 400s. `service_role` has `BYPASSRLS`, so
this is a plain **grant** gap, not RLS.

`_postgresql.yaml` now grants `USAGE` + `ALTER DEFAULT PRIVILEGES FOR ROLE app`
on the `storage` schema at initdb, so a **fresh** cluster is covered (default
privileges apply to the tables storage-api creates *later*, as `app`). An
already-migrated cluster needs the grants applied to its existing tables once
(§9).

Separately, Shelf expects three buckets to **pre-exist** and never creates them
(`utils/storage.server.ts`, `constants.ts`): `assets` (private, 72h signed URLs),
`profile-pictures` and `files`/`PUBLIC_BUCKET` (public, `getPublicUrl`). These are
app-level rows in `storage.buckets` (a table that only exists after storage-api
migrates), so they can't live in a manifest — insert them Post-install.

---

## 4. Shelf webapp

- **The published image does NOT run migrations** (entrypoint is just
  `node build/server/index.js`) and the `prisma` CLI is pruned out of the prod
  image. The `01-db-migrate` init container runs
  `npx --yes prisma migrate deploy` (hence the npm/prisma FQDNs in the
  NetworkPolicy). If you'd rather not pull from npm at boot, prebuild a migration
  image.
- `ENABLE_PREMIUM_FEATURES: "false"` — every tier check is
  `if (!premiumIsEnabled) return true` (`subscription.server.ts`), so self-hosting
  gets **everything** unlocked (unlimited custom fields, bookings, import/export,
  audits, barcodes). This is the whole point; do not set it true.
- `DISABLE_SSO: "false"` — the SSO `/oauth/callback` **403s** if SSO is disabled.
- `DISABLE_SIGNUP: "false"` — **critical & counter-intuitive.** This gates
  whether the OIDC callback provisions a user *and their personal workspace*
  (`createUser`: `shouldCreatePersonalOrg = !config.disableSignup`). Set to
  `true` and login succeeds but the user has no organization ("You do not have
  access to any organization"). Self-serve email signup is already off via
  `GOTRUE_EXTERNAL_EMAIL_ENABLED=false`; access is gated by Pocket-ID.
- **Required-at-boot env even in OIDC-only mode** (Shelf validates these in
  `env.ts`/`instrument.server.js` and crashes if unset):
  - `MAPTILER_TOKEN` — non-empty. Sourced from `shelf-secret` (openbao). The
    provider is **hardcoded** to MapTiler in `components/location/map.tsx`
    (`maptiler(MAPTILER_TOKEN, "streets")`) — there is **no env to switch to
    OSM**, and the token ships to the browser bundle (lock it to
    `shelf.$ROOT_DOMAIN` in the MapTiler dashboard). Any non-empty value boots;
    an invalid one just fails to render the 240px location-preview map (only on
    Location detail pages). OSM tiles would require dropping the `provider` prop
    — a source patch/fork, deliberately avoided. Free tier (100k loads/mo) is
    ample for single-user.
  - `SMTP_HOST` — non-empty. `SMTP_PWD`/`SMTP_USER` may be empty. No mail is sent
    with OIDC-only single-user; point at a real relay for invites/notifications.
- `NODE_EXTRA_CA_CERTS: /certs/homelab.pem` — server-side calls to `SUPABASE_URL`
  hairpin through the internal gateway (homelab-CA cert). Node **appends** this
  to its trust store.
- `CHECKPOINT_DISABLE: "1"` (on both `01-db-migrate` and `app`) — stops Prisma's
  telemetry / version-check call to `checkpoint.prisma.io`. That request is
  fire-and-forget and failure-tolerant, so blocking it in Hubble is harmless, but
  disabling it removes the blocked-connection noise and a small startup stall.
  Do **not** open egress for it — it's pure telemetry, not a dependency.

### 4.1 "Label branding" is walled even with premium disabled

Workspace → General → **Label branding** shows "This is a premium feature" despite
`ENABLE_PREMIUM_FEATURES=false`. This is an upstream oversight: the base helper
`canHideShelfBranding()` honors the premium flag (`if (!premiumIsEnabled) return
true`), but `settings.general.tsx` wraps it in a **second gate that ignores the
flag**:

```ts
const canHideBrandingForThisWorkspace =
  canHideBranding && (org.type === TEAM || user.tierId === "tier_1");
```

A **personal** workspace on the default **`free`** tier fails the second clause, so
the UI toggle is disabled *and* the save action force-resets `showShelfBranding =
true` whenever the gate is false. The actual label renderers, however, read
`Organization.showShelfBranding` **directly with no tier check**
(`api+/assets.$assetId.generate-code-obj.ts`, `kits.$kitId…`,
`assets.get-assets-for-bulk-qr-download.ts`).

**Fix (recommended):** assign the Plus tier — `UPDATE public."User" SET "tierId" =
'tier_1'` (post-install step 3). It satisfies the gate for personal workspaces, so
the toggle is enabled and persists across settings saves; FK-safe (`User.tierId →
Tier.id`, `tier_1` + its `TierLimit.canHideShelfBranding=true` are seeded by
migrations), and with billing disabled it has no other side effects. (Alternative:
set `Organization."showShelfBranding" = false` directly — works because rendering
reads the column, but any later *General* settings save resets it to `true`.)

---

## 5. SSO — Pocket-ID (OIDC) via a SAML bridge

Goal: log in via **Pocket-ID** (OIDC-only) with **no Shelf fork**.

```text
browser ─► shelf /sso-login ─(DEFAULT_SSO_DOMAIN)─► GoTrue /sso ─SAML AuthnRequest─►
SATOSA (shelf-sso) ─OIDC code flow─► Pocket-ID ─► SATOSA ─signed SAML Response─►
GoTrue /sso/saml/acs ─► shelf /oauth/callback#access_token=…
```

### 5.1 Why SAML: Shelf only accepts SAML SSO sessions

Shelf has email/OTP + **SAML** SSO (via GoTrue's native SAML), no OIDC. We used
to fake it with GoTrue's `keycloak` OAuth provider + a Caddy path-rewriting shim,
landing on Shelf's `/oauth/callback`. Shelf commit
[`cd5d42e`](https://github.com/Shelf-nu/shelf.nu/commit/cd5d42ecf) (2026-10-01,
"accept only SSO sessions in the callback") broke that for good: the callback now
calls `assertSsoAuthenticatedSession`, which **403s** ("Single sign-on required")
unless the access token's `amr` contains `sso/saml`
(`utils/sso.server.ts:154`). An OAuth login carries `amr=oauth`. It also reads
name/group claims **only** from `auth.identities` rows with
`provider LIKE 'sso:%'`. No env toggles either.

So the login has to be a real GoTrue SAML login. Pocket-ID has no SAML IdP
(feature requests #604/#1250 closed), hence a translator in between.

### 5.2 SATOSA = SAML IdP frontend + OIDC RP backend

[SATOSA](https://github.com/IdentityPython/SATOSA) (official
`mirror.gcr.io/library/satosa` image) is a stateless protocol proxy (state lives in an
encrypted cookie). Config in `resources/sso/`:

- `backend.yaml` — OIDC RP against `https://id.$ROOT_DOMAIN` (discovery at
  startup). Redirect URI is `<BASE>/<backend name>` =
  `https://shelf-sso.$ROOT_DOMAIN/pocketid` → that's the
  `PocketIDOIDCClient.callbackUrls`. Scopes `openid email profile groups`.
- `frontend.yaml` — SAML IdP. Entity ID / metadata:
  `https://shelf-sso.$ROOT_DOMAIN/idp/metadata`; SSO endpoints are prefixed with
  the backend name: `/pocketid/sso/{redirect,post}`.
  - **NameID = Pocket-ID `sub`, format persistent.** GoTrue rejects assertions
    without a persistent NameID (or `subject-id` attribute).
  - **`sign_assertion: true`** — GoTrue's SP metadata says
    `WantAssertionsSigned="true"`; signing only the response isn't enough.
- `internal_attributes.yaml` — OIDC claim → SAML attribute:
  `email→mail`, `given_name→givenName`, `family_name→sn`, `groups→isMemberOf`
  (emitted with `urn:oid` names + FriendlyName; GoTrue matches either).
- `sp-gotrue.xml` — GoTrue's SP metadata, **hand-written** (entityID + ACS only).
  GoTrue's live `/sso/saml/metadata` re-generates its cert on every start, and
  the IdP doesn't require signed AuthnRequests, so the cert isn't needed.
- `ping.yaml` — `/ping` for probes.
- The container bypasses the image's `docker-entrypoint.sh` (it writes sample
  configs into `/etc/satosa`, incompatible with a read-only rootfs) and runs
  `gunicorn satosa.wsgi:app` directly with `SATOSA_CONFIG`.
- `REQUESTS_CA_BUNDLE` — Python `requests` uses certifi, not the system bundle;
  point it at the mounted homelab CA bundle or discovery to `id.$ROOT_DOMAIN`
  fails.

### 5.3 GoTrue side: SAML enabled, provider registered by an init container

- `GOTRUE_SAML_ENABLED=true`, `GOTRUE_SAML_PRIVATE_KEY` = **base64 of a DER
  PKCS#1** RSA ≥2048 key (not PEM, not PKCS#8 — GoTrue refuses to start).
- `GOTRUE_SAML_EXTERNAL_URL=https://shelf-supabase.$ROOT_DOMAIN/auth/v1` — SAML
  URLs are derived as `<that>/sso/saml/{acs,metadata}`. Without it GoTrue uses
  `API_EXTERNAL_URL` (no `/auth/v1`) → unrouted ACS. Same trap as the old
  keycloak redirect URI.
- The SSO provider + its domain live **in the DB** (`auth.sso_providers`,
  `auth.sso_domains`), created via `POST /admin/sso/providers`. The `sso` pod's
  init containers do this on every rollout:
  1. `01-metadata` — `satosa-saml-metadata` renders the IdP metadata offline
     (needs the IdP cert + Pocket-ID discovery).
  2. `02-register-provider` — `register-sso-provider.py` **upserts** the provider
     for `DEFAULT_SSO_DOMAIN` (PUT if one already owns the domain, else POST)
     with the metadata and the attribute mapping
     `{email:mail, firstname:givenName, lastname:sn, groups:isMemberOf[]}`.
     Non-standard claim names land in `identity_data.custom_claims`, exactly where
     Shelf reads `firstname`/`lastname`/`groups`.
- ⚠️ **Never delete/recreate the provider.** Identities are keyed
  `provider = 'sso:<provider uuid>'`; a new UUID orphans every linked identity and
  the next login creates duplicate users. The upsert keeps the UUID stable.
- Shelf: `DEFAULT_SSO_DOMAIN=$ROOT_DOMAIN` makes `/sso-login` jump straight to
  `signInWithSSO(domain)` (no domain prompt). Uses the implicit flow, so tokens
  arrive in the `/oauth/callback` URL fragment as before.

### 5.4 Account linking — GoTrue never links SSO logins by email

GoTrue's SAML ACS links only to an identity with the same
`(provider='sso:<id>', provider_id=<NameID>)` (or same-provider email); it never
merges into a non-SSO user (`models/linking.go:21`). A pre-existing account
therefore needs a **seeded identity row** (Post-install step 4), the same trick
Shelf's own "convert to SSO" admin action uses. Don't use that action here: it
also deletes the password identity and sets `User.sso = true` (→ §8).

Shelf additionally refuses an SSO login onto an account whose
`User.sso = false` **and** whose auth user has `app_metadata.provider = 'email'`
("Account not on single sign-on yet", `utils/sso.server.ts:567`). Post-install
step 5 rewrites that field; password login keeps working.

### 5.5 Registering the SSO domain changes legacy login rules

With `$ROOT_DOMAIN` in `auth.sso_domains`, Shelf's `sso-enforcement` refuses
password/OTP login for addresses on that domain **that have no Shelf account**
(they must use SSO). Existing `sso = false` accounts keep password/OTP login,
because no workspace has SSO enforcement (`SsoDetails`) configured.

---

## 6. CORS — `GOTRUE_CORS_ALLOWED_HEADERS: "*"`

Shelf's browser JS calls `${SUPABASE_URL}/auth/v1/user` cross-origin with an
`apikey` header. GoTrue's default CORS allow-list omits `apikey` (Kong normally
handles it), so the preflight dropped `Access-Control-Allow-Origin` and the
browser hung on "connecting your account". Enumerating headers is **not** enough:
GoTrue bundles **rs/cors v1.11.0**, which matches multi-header preflights with a
sorted-set `Subsumes()` (cors.go:368) that rejects the browser's header order
unless `allowedHeadersAll` is set. Single-header requests pass; real (multi-
header) preflights fail. `"*"` sets `allowedHeadersAll` and short-circuits the
check.

---

## 7. `/sso-login`

Shelf's own `/sso-login` route is used as-is: `DEFAULT_SSO_DOMAIN` makes its
loader redirect straight to GoTrue's `/sso` (`routes/_auth+/sso-login.tsx:115`).
The old HTTPRoute `RequestRedirect` that shadowed it is gone.

---

## 8. User provisioning — the `sso` flag

Even with a personal workspace created, an OIDC user lands on
`/sso-pending-assignment` ("No workspace assigned"). Cause: `createUser` sets
`User.sso = true` for anyone coming through the SSO callback, and
`oauth.callback.tsx:147` hides the personal workspace for SSO users
(`isSSO && !hasTeamOrgs → redirect`), expecting an admin/SCIM to assign them to a
**team** org. `updateUserFromSSO` does **not** rewrite `sso` on later logins, so
flipping it once sticks — this is the **Post-install step 1**
(`UPDATE public."User" SET sso = false …`).

**Systemic:** every new OIDC user gets `sso=true` and needs the flip; no env
toggle exists. Alternative: create a shared **team** org and assign users via
`UserOrganization` (then `hasTeamOrgs=true`).

---

## 9. One-time / manual operations (not in Git)

The routine per-user SQL is at the top (**Post-install**). These are the
**situational** ones you won't normally need:

| When | SQL / action | Why |
| ---- | ------------ | --- |
| Existing cluster (initdb already ran) | the role + `CREATE SCHEMA auth/storage` from §2.2 | `postInitApplicationSQL` won't re-run |
| Existing cluster, storage-api already migrated | `GRANT USAGE ON SCHEMA storage …` + `GRANT ALL ON ALL TABLES/SEQUENCES IN SCHEMA storage …` to `anon, authenticated, service_role` | `ALTER DEFAULT PRIVILEGES` in `_postgresql.yaml` only covers tables created *after* it; pre-existing ones need an explicit grant (§3.2) |
| After flipping search_path on a live DB | `DROP SCHEMA auth CASCADE; CREATE SCHEMA auth AUTHORIZATION app;` restart GoTrue | migration-tracker moved schemas (§2.4) |
| Re-provision an org-less user | `DELETE FROM public."User" WHERE email = …` then re-login | lets `createUser` rebuild the workspace |
| Secrets in openbao `kubernetes/shelf-system/shelf` | `SESSION_SECRET`, `INVITE_TOKEN_SECRET`, `JWT_SECRET`, `ANON_KEY`, `SERVICE_ROLE_KEY`, `MAPTILER_TOKEN` | ANON/SERVICE are JWTs signed with JWT_SECRET (role anon/service_role); MAPTILER_TOKEN is your MapTiler API key (§4) |
| SAML secrets, same openbao path | `GOTRUE_SAML_PRIVATE_KEY`: `openssl genrsa -traditional 2048 \| openssl rsa -outform DER -traditional \| base64 -w0`; `SATOSA_IDP_KEY` + `SATOSA_IDP_CERT`: `openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=shelf-sso -keyout idp.key -out idp.crt` (PEM); `SATOSA_STATE_ENCRYPTION_KEY`: `openssl rand -hex 32` | §5.3. Rotating the IdP cert is fine — the next `shelf-sso` rollout re-uploads the metadata to GoTrue |

---

## 10. QR codes — pre-generated only, and gated behind super-admin

Symptom: visiting `https://shelf.$ROOT_DOMAIN/qr/<random-string>` returns
**"QR code not found"** (404) instead of the "create asset" flow.

This is **by design, not a missing setting.** The `/qr/$qrId` loader
(`routes/qr+/_public+/$qrId.tsx`) calls `getQr({ id })`, which is a
`db.qr.findUniqueOrThrow` **by primary key** (`qr/service.server.ts:68`). QR ids
are server-generated **cuids** (`id: id()`), never arbitrary strings — so an
invented path like `/qr/kjsdhfgkjd` has no matching row and always 404s. There
is no env/UI toggle that changes this.

The "scan a blank code → create asset" feature only works for rows that
**already exist** but aren't linked yet. The loader branches on row state:

| `Qr` row state | Redirect | Meaning |
| -------------- | -------- | ------- |
| no row | 404 "QR code not found" | invented/foreign id |
| `organizationId = NULL` | → `claim` | **unclaimed** print code |
| belongs to your org, `assetId` & `kitId` NULL | → `link` | **orphaned** code → link existing / **create new asset** |
| linked | → the asset/kit | normal |

Blank codes are minted by two generators, and **both are only reachable from the
super-admin dashboard** (`generateUnclaimedCodesForPrint` and
`generateOrphanedCodes` in `qr/service.server.ts`; called from
`routes/_layout+/admin-dashboard+/qrs.*` and `org.$organizationId.qr-codes.tsx`).
The dashboard is guarded by `requireAdmin` (`utils/roles.server.ts:31`), which
checks the `ADMIN` row in the implicit m2m join `"_RoleToUser"`. **Nothing in
env or the OIDC flow grants this** — assign it via **Post-install step 2**
(`Role` + `_RoleToUser` insert).

Then log out/in → `/admin-dashboard` → **QR codes** (unclaimed print batch) or a
given org's QR-codes page (orphaned) → enter an amount → it creates real
cuid-backed rows and a downloadable ZIP of PNGs. Scan **those** and you reach the
claim / link / create-asset flow. Normal asset creation still auto-mints a QR;
this dashboard is only for pre-printing blanks.

---

## 11. Email — OTP codes and the shared recovery timer

Symptom: **"Forgot password" never delivers a mail**, while "Login by OTP" does.

Two independent causes, both fixed in `helmrelease.yaml`:

### 11.1 `/recover` is silently rate-limited by the preceding `/otp`

GoTrue's magic-link and password-recovery flows **share one DB timer**:
`sendMagicLink` reuses `users.recovery_sent_at` on purpose ("Magic Link is just a
recovery with a different template", `internal/api/mail.go:486`), and both gate on
`SMTP.MaxFrequency`, which defaults to **1 minute** (`conf/configuration.go:1169`).
Shelf's *Forgot password* link sits on the login page right under the OTP form, so
the usual click order (try OTP login → give up → forgot password) lands inside
that window and GoTrue answers `429 over_email_send_rate_limit`.

It fails **silently** because `supabase-js` returns errors instead of throwing and
Shelf's `sendResetPasswordLink` never inspects the result
(`modules/auth/service.server.ts`: `await getSupabaseAdmin().auth.resetPasswordForEmail(email)`),
so the route still redirects to step 2 "enter OTP". Confirmed in the logs:
GoTrue `POST /recover 429` at the same second as webapp `POST /forgot-password.data 202`.

Fix: `GOTRUE_SMTP_MAX_FREQUENCY: "5s"`. (Upstream-side this is a Shelf bug; the
per-hour cap `GOTRUE_RATE_LIMIT_EMAIL_SENT` (default 30) still applies.)

### 11.2 The built-in templates carry a link, not the code

Shelf asks the user to **type a 6-digit code** in both flows, but GoTrue's default
`recovery` / `magic_link` bodies only render `{{ .ConfirmationURL }}`
(`internal/mailer/templatemailer/templatemailer.go:43-53`) — no `{{ .Token }}`.
The magic-link mail *appears* to work only because clicking its link hits
`/verify` and logs you in; recovery has no such escape hatch (its link redirects
to `SITE_URL` with the tokens in the URL fragment, which Shelf doesn't consume).

`GOTRUE_MAILER_TEMPLATES_*` takes a **URL** — GoTrue fetches it over HTTP
(`template.go:477`, no `file://`), so it can't just be a mounted file. A tiny
in-namespace Caddy (`templates` controller, formerly the OIDC shim) serves
`resources/mail-{recovery,magic-link}.html` under `/templates/*`, and GoTrue
points at `http://shelf-templates.shelf-system.svc.cluster.local:8080/…`.
Plain HTTP on purpose: in-cluster, and it avoids the CA/TLS dance.

**Coupling to note:** template fetch failures make GoTrue fail the *send*, so a
broken `templates` pod breaks OTP and recovery mail. The Caddy binary still needs
`NET_BIND_SERVICE` (its file capability can't be exec'd under `drop: [ALL]` +
NoNewPrivs otherwise).

---

## 12. Assumptions worth revisiting

- **Cert for `shelf-sso.$ROOT_DOMAIN`** relies on the same wildcard/cert-manager
  path as the other `*.$ROOT_DOMAIN` hosts.
- **Shelf image pinned by digest** but there's no semver tag stream — Renovate
  can't bump it cleanly.
- **`npx prisma migrate deploy` at init** pulls from npm on every webapp start
  (allowed in the NetworkPolicy). Consider a prebuilt migration image.
- GoTrue OAuth-provider approaches (built-in `keycloak` + Caddy shim; custom
  OIDC providers, which also hit GoTrue's private-IP SSRF guard) are **dead**:
  Shelf only accepts `amr=sso/saml` sessions since `cd5d42e` (§5.1).
