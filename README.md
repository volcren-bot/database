# Volcren database

The Supabase backend for [Volcren](https://volcren.com): Postgres schema, migrations, tests, and the self-hosted stack that runs it.

## What's in the database

| Schema     | Contents |
|------------|----------|
| `public`   | HMAC helper and the signed `webhook()` trigger that tells the webapp when a revision goes live. |
| `profiles` | One profile per Discord user: username, avatar, role (`user` → `administrator`). No emails or provider IDs. Also bans, impersonation logs and scripter applications. |
| `scripts`  | Scripts, their metadata (stage, type, price), and revisions whose encrypted files live in the `scripts` storage bucket. Also share codes and grants, deploy tokens, and the client releases revisions are pinned to. |
| `payments` | Credit and earnings ledgers, cached balances, payments from providers, usage sessions billed by the minute, and referrals. |
| `stats`    | Per-user and per-script stats, sanity limits, online counts, and announced achievements. |
| `info`     | Versioned legal documents and who accepted them, and messages between administrators and users. |
| `feedback` | Script scores, bug reports and feature requests, with their conversations. |
| `webhooks` | Users' webhook endpoints and the queue of deliveries to them. |
| `storage`  | RLS policies for the `scripts` and `imgs` buckets; `assets` and `client` are written only by `service_role`, which bypasses RLS. |

### Key ideas

- **Discord-only sign-in.** Sign-ups from any other provider are rejected, and OAuth emails are replaced with a synthetic `<id>@volcren.com` address.
- **Credits.** All money is in integer microcredits: 1,000,000 microcredits = 1 CREDIT = 1 EUR. Premium scripts have a price in microcredits per hour, billed by the minute. Running more than one session at once adds a fee per extra one. Authors earn the script's part after the platform fee (`payments.config.platform_fee_bps`, 20% by default), except what was paid with bonus credits.
- **Usage sessions.** The API opens a session with `payments.start_session`, the loader's heartbeats, passed on by the API (`heartbeat_user_session`), charge every elapsed minute, and the session ends on stop, timeout (pg_cron sweeps stale sessions every minute), or insufficient credits.
- **Revision lifecycle.** A script revision is created `pending`, its files are uploaded to `scripts/<id>/<9-digit revision>/`, and `scripts.publish_version` makes it `live` once every listed file exists, its encryption key is stored and it passed the script check.
- **Append-only ledgers.** Ledger rows can't be updated or deleted and deliberately don't reference profiles or scripts, so financial history survives deletions.

## Repository layout

```
supabase/
  schemas/        Declarative schema, one file per schema, applied in filename order
  migrations/     Migrations generated from the schemas (plus hand-written data steps)
  tests/database/ pgTAP tests
  config.toml     Supabase CLI config for the local stack
docker-compose.yml  Self-hosted Supabase stack (deployed with Coolify)
persistent_storage/ Files mounted into the containers, by service and container path
scheduled_tasks/    Coolify scheduled tasks (nightly schema sync, weekly log trim)
```

## Local development

Requires the [Supabase CLI](https://supabase.com/docs/guides/local-development/cli/getting-started) and Docker.

```sh
supabase start      # start the local stack
supabase db reset   # recreate the database from migrations
supabase test db    # run the pgTAP tests
```

Discord login locally needs `SUPABASE_AUTH_EXTERNAL_DISCORD_CLIENT_ID` and `SUPABASE_AUTH_EXTERNAL_DISCORD_SECRET` in your environment.

### Changing the schema

1. Edit the relevant file in `supabase/schemas/`.
2. Generate a migration: `supabase db schema declarative sync --no-apply --name <name>`, and review it.
3. Add anything the diff can't capture by hand, such as bucket rows or `cron.schedule` calls.
4. Run `supabase db reset` and `supabase test db`.

Don't edit migrations that are already in production; add a new one instead. [CLAUDE.md](CLAUDE.md) has the pitfalls, the conventions and the rules behind each schema.

### Applying a migration to production

Paste the file into the Supabase SQL editor, then record it, since the editor doesn't:

```sql
insert into supabase_migrations.schema_migrations (version, name) values ('<timestamp>', '<name>');
```

## Deployment

The stack in `docker-compose.yml` runs on Coolify. The files under `persistent_storage/` are the contents of Coolify's file mounts, organised as `<service>/<path inside the container>`. Pushing doesn't update them: paste a changed file into Coolify.

The `db-utils` container runs two scheduled tasks:

| Task | Schedule | What it does |
|------|----------|--------------|
| `sync` | daily, 03:00 | Dumps the live schema to `supabase/live_schema.sql`, pushes it to this repo if it changed, and fails if the applied migrations differ from `supabase/migrations/`. Aborts before pushing if the dump looks like it holds a secret. |
| `trim-logs` | weekly, Sunday 00:00 | Deletes old Logflare logs and vacuums the `_supabase` database. |

The webhook trigger reads `WEBHOOK_SECRET` and `WEBHOOK_BASE_URL` from Supabase Vault. When either is missing it does nothing, so local setups work without the webapp.
