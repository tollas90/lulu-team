# Backups

Two copies of everything:

1. **Supabase's own backups** (only on the Pro plan; the Free plan has none).
2. **Nightly off-site copy** (`.github/workflows/backup.yml`): around 02:30 to 04:30 Belgrade time GitHub dumps the
   database, restores it into an empty one to prove that it can be read, encrypts it with `BACKUP_PASSPHRASE` and
   uploads it to the private Cloudflare R2 bucket `lafayette-backups`: 31 days in `daily/`, one copy a month for about a
   year in `monthly/`. Every uploaded file (payslips, documents, sick notes, photos, Z reports) is copied to `files/`,
   encrypted with the same passphrase; a file deleted in the app stays 31 days in `files-removed/`.
   A failed run emails the repo owner and names the missing key.

## One-time setup (owner)

1. Cloudflare > R2 > Create bucket `lafayette-backups` (jurisdiction: European Union).
2. R2 > Manage API tokens > Create API token: Object Read & Write, this bucket only. Note the Access Key ID and the
   Secret Access Key. The Account ID is on the R2 overview page.
3. Supabase > Connect > Session pooler: copy the connection string and put the database password in it.
4. Supabase > Storage > S3 > New access key.
5. GitHub > lulu-team > Settings > Secrets and variables > Actions > New repository secret, one each:
   `SUPABASE_DB_URL`, `BACKUP_PASSPHRASE` (long, random; also in the password manager: without it no backup opens),
   `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `SUPABASE_S3_KEY_ID`, `SUPABASE_S3_SECRET`.
6. GitHub > Actions > Nightly backup > Run workflow, and check that it goes green.

## Restore (test it into the staging project every quarter)

```sh
# download db-YYYY-MM-DD.dump.gpg from R2, then:
gpg --decrypt db-YYYY-MM-DD.dump.gpg > db.dump
pg_restore --clean --if-exists --no-owner --no-privileges -d "$STAGING_DB_URL" db.dump
```

Restore into **staging first**, check it, and only restore over the live project as a last resort.
Some Supabase-managed objects (auth, storage, extensions) report harmless "already exists" errors.

Files: set up rclone with the R2 keys (`r2`) and a `crypt` remote `safe` on `r2:lafayette-backups` with the passphrase and
`filename_encryption = off`, then `rclone copy safe:files/hr-docs ./hr-docs`.
