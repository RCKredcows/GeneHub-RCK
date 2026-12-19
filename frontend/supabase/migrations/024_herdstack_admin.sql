-- =====================================================
-- 024: Read-only account and subscription data for the HerdStack admin page
-- =====================================================
--
-- The HerdStack site has an operator-only admin page that shows GeneHub and
-- HerdLedger subscriptions side by side. It reads GeneHub through a dedicated
-- login role, `herdstack_admin`, which gets NO access to any table. All it can
-- do is call the two functions below:
--
--   herdstack_admin_stats()                    workspace + subscription data
--   herdstack_admin_set_billing_exempt(id, b)  mark a workspace free / not free
--
-- The stats function returns account-level facts only: workspace name, plan
-- status and dates, team size, owner name/email, when it was last used and how
-- many changes were logged. It never returns a workspace's customers, sires,
-- tanks, straws, supplies or activity details -- those stay private to each
-- workspace.
--
-- The role is created NOLOGIN. To let HerdStack connect, the owner sets a
-- password in the Supabase SQL editor (never committed):
--
--   ALTER ROLE herdstack_admin WITH LOGIN PASSWORD '<a long random password>';
--
-- and puts the pooler connection string for that user in HerdStack's
-- GH_ADMIN_DATABASE_URL environment variable.
-- =====================================================

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'herdstack_admin') THEN
        CREATE ROLE herdstack_admin NOLOGIN NOINHERIT;
    END IF;
END
$$;

-- No table privileges at all; only the functions below.
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM herdstack_admin;
GRANT USAGE ON SCHEMA public TO herdstack_admin;
-- Each statement may run for at most 15 seconds.
ALTER ROLE herdstack_admin SET statement_timeout = '15s';


CREATE OR REPLACE FUNCTION public.herdstack_admin_stats()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_from DATE := (date_trunc('month', now()) - INTERVAL '11 months')::date;
BEGIN
    RETURN jsonb_build_object(
        'generated_at', now(),

        -- One row per workspace: account and subscription facts only.
        'tenants', COALESCE((
            SELECT jsonb_agg(row_to_json(t) ORDER BY t.created_at)
            FROM (
                SELECT
                    tn.id,
                    tn.slug,
                    tn.name,
                    tn.status,
                    tn.created_at,
                    tn.subscription_status,
                    tn.trial_ends_at,
                    tn.current_period_end,
                    tn.cancel_at,
                    tn.billing_exempt,
                    (tn.stripe_subscription_id IS NOT NULL) AS has_stripe,
                    (SELECT count(*) FROM employees e
                       WHERE e.tenant_id = tn.id AND COALESCE(e.is_active, TRUE))          AS team,
                    (SELECT e.full_name FROM employees e
                       WHERE e.tenant_id = tn.id AND e.role = 'owner'
                       ORDER BY e.created_at LIMIT 1)                                       AS owner_name,
                    (SELECT ps.email FROM pending_signups ps
                       WHERE ps.slug = tn.slug AND ps.consumed_at IS NOT NULL
                       ORDER BY ps.consumed_at DESC LIMIT 1)                                AS owner_email,
                    (SELECT max(a.created_at) FROM activity_log a WHERE a.tenant_id = tn.id) AS last_activity,
                    (SELECT count(*) FROM activity_log a
                       WHERE a.tenant_id = tn.id AND a.created_at > now() - INTERVAL '30 days') AS changes_30d
                FROM tenants tn
            ) t
        ), '[]'::jsonb),

        -- How much the app is being used, all workspaces together, by month.
        'activity_by_month', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('m', m, 'n', n, 'workspaces', w) ORDER BY m)
            FROM (
                SELECT to_char(date_trunc('month', created_at), 'YYYY-MM') AS m,
                       count(*) AS n, count(DISTINCT tenant_id) AS w
                FROM activity_log
                WHERE created_at >= v_from
                GROUP BY 1
            ) x
        ), '[]'::jsonb),

        -- Sign-up funnel: checkouts started vs. finished, by month.
        'checkouts_by_month', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('m', m, 'started', s, 'completed', c) ORDER BY m)
            FROM (
                SELECT to_char(date_trunc('month', created_at), 'YYYY-MM') AS m,
                       count(*) AS s, count(consumed_at) AS c
                FROM pending_signups
                WHERE created_at >= v_from
                GROUP BY 1
            ) x
        ), '[]'::jsonb)
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.herdstack_admin_set_billing_exempt(p_tenant UUID, p_exempt BOOLEAN)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    UPDATE tenants SET billing_exempt = p_exempt, updated_at = now() WHERE id = p_tenant;
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.herdstack_admin_stats()                         FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.herdstack_admin_set_billing_exempt(UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.herdstack_admin_stats()                         TO herdstack_admin;
GRANT EXECUTE ON FUNCTION public.herdstack_admin_set_billing_exempt(UUID, BOOLEAN) TO herdstack_admin;
