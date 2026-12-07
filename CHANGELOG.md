# Changelog

## 0.6.1

Forward-ports 0.5.3 and 0.5.4. Codes issued by 0.6.0 stop working.

### Changed

- Enrollment codes are 6 digits (were 13 base32 characters). They still expire after 15 minutes. Spaces and dashes in a submitted code are ignored.
- A code's hash is bound to its user, so two users can hold the same code.
- Every claim attempt for an email counts against all of that user's live codes. After 5 attempts they stop working, and the user must request a new code. Needs the new `enrollment_tokens.attempts` migration.
- Enrollment codes are hashed with HMAC-SHA256, keyed by `config :replicant_server, :enrollment_code_secret`. A copy of the database alone no longer reveals live codes. A host app must set the key; the library raises when it mints or checks a code without one.

### Added

- `consume_enrollment/2`: redeems a code and returns the user without minting a credential, for host apps that run their own sessions.

## 0.6.0

Following publications, share-link helpers and usernames.

### Added

- `Publications.follow/2` gets or creates the one live following publication of a source the caller owns. A new one is private and in no scope. A frozen one is refreshed from the source and unfrozen.
- `Publications.freeze/2` stops a following publication from following its source. A plain publication returns `{:error, :not_found}`. It emits an upsert in every collection scope the publication is in.
- Writes to a source through `update_document`, `replace_content` and the upload update path change its following publication in the same transaction. A source delete freezes it. The upload path and the context path behave the same.
- The envelope has a `frozen` boolean. It is additive; older clients ignore it. The golden fixture `test/fixtures/wire/v2_frames.json` is re-recorded. A client that vendors it should update its copy.
- `Collections.ensure_private/2` creates a private collection for an owner, or returns the owner's existing one. A name held by someone else returns `{:error, :name_taken}`.
- `Publications.copy_to_user/2` copies a publication the user can read into a new editable document in their own scope. The copy links to the publication through `derived_from` and takes the reader's author name. It reads the publication without locking it.
- `ChangeEvent` has a virtual `doc` field. `Feed.broadcast/2` sends `event.doc` when it is set, so a follower's events carry the follower.
- Users have a unique, lowercase `username`: 2 to 32 characters from `a-z`, `0-9`, `_` and `.`, without `..`.
- `Accounts.update_profile/2` sets `username` and `display_name`. Either can be cleared.
- `Accounts.get_user_by_username/1` looks a user up without regard to case.
- `Accounts.normalize_username/1` trims, removes one leading `@`, and lowercases ASCII only.

### Changed

- `Publications.publish_update/2` refuses a following publication with `{:error, :not_found}`.
- `Documents.replace_content/2` refuses to edit a following publication with `{:error, :not_found}`.
- Dedupe keeps the document that has a following publication, instead of the oldest.
- Dedupe skips a group with more than one followed document. The report has a new `skipped` list, and groups have a new `followed` field. `mix replicant.dedupe_documents` prints the skipped groups.

### Migrations

Run `mix ecto.migrate`. Adding `follows_source` with a constant default only changes metadata on PostgreSQL 11 and later. The unique index is built without `CONCURRENTLY`, so it takes a brief `SHARE` lock on `documents` while it scans. Writes to `documents` wait for that time.

- `publication_follow_and_frozen` adds `follows_source` (default false) and `frozen_at` to `documents`. It adds a unique index that allows one live follower per source.
- `lowercase_usernames` lowercases existing usernames and adds the check constraint `users_username_lowercase`.

Before migrating, check that no usernames collide when lowercased. The migration fails on a collision.

```sql
SELECT lower(username), count(*) FROM users WHERE username IS NOT NULL GROUP BY 1 HAVING count(*) > 1;
```

## 0.5.2

### Changed

- A client on protocol version 2 or later that isn't the server's version now connects and is refused at channel join with the fatal `update_required`, instead of HTTP 426 at the websocket upgrade. Browsers can't read the status of a refused upgrade, so an outdated browser client retried forever; every v2 client already stops on a join refused with `update_required`. Every `sync:*` topic now routes to `Sync.Channel`, which only accepts `sync:v2` at the server's version. Clients below version 2 still get HTTP 426.

## 0.5.1

### Changed

- `list_public_documents` and `get_public_document` return only live documents in a public collection (`Scopes.public_documents_query/0`), the same rule sync uses to serve publications. A publication in no public collection, or an owned document marked public, is no longer listed. `get_public_document` returns nil for an id that is not a UUID instead of raising.

### Added

- `list_publications/1` and `get_publication/1` read every live publication, whether or not a public collection holds it, so a host app's admins can still find and unpublish one the public readers no longer return.

## 0.5.0

Sync protocol v2 (DEV-1151). Hard cut: v1 clients are refused at socket connect.

### Added

- `sync:v2` channel; the protocol version is checked at socket connect (`update_required`).
- Per-scope change feed: `get_changes_since`, `get_snapshot`, `change` pushes with `seq`/`prev_seq`. Scopes are `own` and `collection:<name>`.
- `upload` (create/update/delete), deduplicated on `(upload_id, base_hash)`.
- `upload` delete takes an optional `base_hash`, the version the delete was made on. When it is not the stored `content_hash` the reply is `hash_mismatch` (with `current_hash` and `current_seq`) and nothing is deleted. Without it the delete is unconditional.
- `get_document`; a deleted document replies `deleted` with `current_seq`.
- Publications (read-only, changed only by `publish`, `publish_update`, `unpublish`) and collections. `collection:curated` is replicated to every user.
- 90-day retention of change events and stored upload replies; older cursors get `cursor_too_old`.
- Join replies `clock_skew` (`is_fatal: false`, with `server_time` in unix seconds) when the HMAC timestamp is outside the 5-minute window. Every other join auth failure stays `auth_invalid` (fatal).

### Changed

- Creating a document never deduplicates by content hash.
- The sender now receives its own changes.
- A `get_changes_since` page reads its feed events and documents in one transaction, so `next_cursor` matches the document state in the page.
- Canonical hashing escapes control characters as lowercase `\u00xx` (serde_json). Shared fixture: `test/fixtures/content_hash_fixture.json`.
- `create_public_document` creates an authorless publication in curated; `delete_public_document` unpublishes it. `create_document/2`, `update_document/4` and `delete_document/2` no longer take options.

### Removed

- v1 channel events (`create_document`, `update_document`, `delete_document`, `request_full_sync`, v1 `get_changes_since`, `transform_operations`), the `sync:user:*` and `sync:public` topics, and the OT modules.

### Protocol summary

Protocol version is checked at socket connect (wrong or missing version → HTTP 426, `update_required`). HMAC auth happens at the `sync:v2` join. Fatal error codes are `update_required`, `auth_invalid` and `account_disabled`; all others, including `clock_skew`, are transient. Change events and stored upload replies retain for 90 days; a cursor older than the `trim_watermark`, or past the feed head, gets `cursor_too_old`.

### Host (entonal-web-app) follow-ups

- Mount the websocket error handler so old/wrong-version clients get HTTP 426 with a JSON `update_required` body instead of a raw socket failure:

  ```elixir
  socket "/socket", ReplicantServer.Sync.Socket,
    websocket: [error_handler: {ReplicantServer.Sync.Socket, :handle_error, []}]
  ```

- Set `config :replicant_server, :retention, enabled: false` in the host's `config/test.exs` (F9).
- Public-document views must read `author_id`, not `user_id`.
- `create_public_document` now creates a curated publication: it no longer dedups by content hash, and returns `{:error, :insert_failed}` on failure.
- `delete_public_document` returns `{:error, :not_found}` for a document that is not published.
- Owners' lists no longer show public documents — the migration makes no private copies, so a published document leaves the owner's list.
- `replace_content/2` can return `{:error, :stale, current}` when the document passed in is no longer the stored version; nothing is written. Reload and retry, or show the conflict.
- Set the socket's websocket `max_frame_size` to about 2 MiB (`websocket: [max_frame_size: 2_097_152, ...]`), so an oversized frame is refused before it is decoded; uploads are capped at 1 MiB.

### Deploy

Migrations run on host boot. They convert every public document into a publication in place: an owned document keeps its id, its owner becomes `author_id`, and no private source copy is made (it leaves the owner's list). All publications are seeded into curated, and every document gets a seq and a recomputed hash. A document whose content is not a JSON object is quarantined: it is soft-deleted, its content becomes `{}`, and the original is kept at `provenance->'quarantined_content'`. The migrations cannot be rolled back. Release with the v2 client and Entonal build. The host app must read `author_id` for publications.

#### Release checklist (hard cut — ships with the v2 Rust client and Entonal build)

The host (entonal-web-app) deploys with Kamal and runs `ReplicantServer.Release.migrate` on container start. The commands below are a checklist for the host repo; the host operator must confirm them against its Kamal config before the release.

1. Take a DB backup. The migrations cannot be rolled back.
2. Dry-run both migrations against a `pg_dump` of production. Compare document counts, publications, curated membership and hashes against the pre-migration data. Then run the checks below.
3. Tag `v0.5.0`. In the host, bump the dependency tag and `mix.lock`, then build and push the new image (the host's tag pipeline, or `kamal build push`).
4. Stop the v1 app, so no v1 write lands after the seq assignment step (that row's seq would stay 0): `kamal app stop`.
5. Run the migrations once on the new image: `kamal app exec --version=<new version> 'bin/migrate'` (a one-off container; `--reuse` only works while a container of that version is running).
6. Deploy: `kamal deploy --skip-push --version=<new version>`. The boot-time migrate is now a no-op.
7. Run the checks below against production.

Checks (dry run and post-deploy):

- `SELECT count(*) FROM documents WHERE seq = 0` must be `0`.
- Report the quarantine count: `SELECT count(*) FROM documents WHERE provenance ? 'quarantined_content'`. Before the migration the same rows are `SELECT count(*) FROM documents WHERE jsonb_typeof(content) <> 'object'`.

## 0.4.5

Sync-base verification (DEV-1037).

### Added

- `get_document` channel op, so a client that detects a revision gap can resync
  one document instead of requesting a full sync. It falls back to public
  documents when the requested id is not owned by the caller.

### Fixed

- `update_document` rejects a nil `content_hash` rather than accepting an
  unverifiable write.
- `compute_hash` canonicalizes float formatting and key ordering for maps with
  more than 32 keys, so server and client hashes agree.

### Note

`mix.exs` previously carried `0.1.0` and was never bumped; releases were tracked
by git tag alone. It now matches the release version.

### Deploy

This version must not reach production until the client 0.5.0 pin ships in an
Entonal release. Its nil-hash rejection breaks updates from 0.4.x clients,
which still send a nil `content_hash`.

Any `content_hash` stored before this release for a document with more than
32 keys in a map, or a float `v` where `|v| >= 1e16` or `|v| < 1e-5`, is
stale by format (computed with the old, non-canonical formatting). No
migration or rehash is needed — the hash self-heals on that document's next
successful update.
