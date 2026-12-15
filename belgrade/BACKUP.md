# Backups

Two copies of everything:

1. **Supabase's own backups** (only on the Pro plan; the Free plan has none).
2. **Nightly off-site copy** (`.github/workflows/backup.yml`): at 02:30 Belgrade time GitHub dumps the
   whole database, encrypts it with `BACKUP_PASSPHRASE`, and uploads it to the private Cloudflare R2
   bucket `lafayette-backups`. It keeps 31 days in `daily/` and a copy from the 1st of each month for
   about a year in `monthly/`. The photo and Z-report files are mirrored to `storage/` once the Supabase
   S3 keys are added. A failed run emails the repo owner.

## One-time setup (owner)

1. Cloudflare > R2 > Create bucket `lafayette-backups` (location Europe / EU jurisdiction).
2. R2 > Manage API tokens > Create token: Object Read & Write, this bucket only. Note the Access Key ID,
   Secret Access Key and the Account ID.
3. Supabase > Connect > Session pooler: copy the connection string and put the database password in it.
4. GitHub > lulu-team > Settings > Secrets and variables > Actions > New repository secret, one each:
   `SUPABASE_DB_URL`, `BACKUP_PASSPHRASE` (long random; also save it in the password manager),
   `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`.
   Optional for files: Supabase > Storage > S3 > New access key, saved as `SUPABASE_S3_KEY_ID`, `SUPABASE_S3_SECRET`.
5. GitHub > Actions > Nightly backup > Run workflow, and check that it goes green.

## Restore (test it into the staging project every quarter)

```sh
# download db-YYYY-MM-DD.dump.gpg from R2, then:
gpg --decrypt db-YYYY-MM-DD.dump.gpg > db.dump
pg_restore --clean --if-exists --no-owner --no-privileges -d "$STAGING_DB_URL" db.dump
```

Restore into **staging first**, check it, and only restore over the live project as a last resort.
Some Supabase-managed objects (auth, storage, extensions) report harmless "already exists" errors.
