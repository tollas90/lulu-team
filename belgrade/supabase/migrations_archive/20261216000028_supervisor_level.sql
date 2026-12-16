-- Supervisor access level (decision 5, 15 Dec 2026): supervisors sign in with email plus passkey or 2-step code,
-- like managers. A new enum value must be committed before other changes can use it, so it has its own migration.
alter type public.app_role add value if not exists 'supervisor' after 'staff';
