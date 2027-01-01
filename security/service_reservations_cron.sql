-- pg_cron already exists on this project. Install after service_reservations.sql.
-- The worker is not exposed to public callers; the job runs under its installer role.
SELECT cron.schedule('npx-service-reservations-start','* * * * *','SELECT public.pos_activate_due_reservations(100);');
