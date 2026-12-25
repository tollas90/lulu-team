-- Contract type, hours, working days, leave days and employer: read only through public.contract_fields (group HR, owners).
-- Applied after the app of v247 is live, which no longer asks for these columns.
revoke select (contract_type, annual_leave_days, employer_id, week_hours, work_days) on public.people from authenticated;
