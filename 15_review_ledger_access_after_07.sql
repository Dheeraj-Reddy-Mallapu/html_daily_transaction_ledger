-- =============================================================================
-- PRAGAMENT LEDGER: REVIEW LEDGER ACCESS LEFT BY THE OLD 07 BACKFILL
-- File: 15_review_ledger_access_after_07.sql
-- =============================================================================
--
-- READ-ONLY. This file changes nothing. Safe to run any time.
--
-- Why: the old version of 07 gave every auth user that existed when it ran an
-- active Ledger 'accountant' row in public.app_access (and re-activated any
-- deactivated Ledger row). 09 made the access helpers strict again, but those
-- rows are still there, so those users can still open the Ledger money pages.
--
-- This cannot be undone automatically: app_access has no created_at column,
-- so a row 07 made looks the same as one an admin made. Run this, then have a
-- Ledger admin deactivate each row that should not be there (template below).
--
-- Columns:
--   also_other_app    the user also has a Diary/teacher row (likely a teacher)
--   same_time_rows    how many Ledger rows share this row's updated_at; the
--                     07 backfill wrote all its rows in one transaction, so a
--                     large number here is a strong hint the row came from 07
-- =============================================================================

SELECT
  u.email,
  a.app_role,
  a.is_active,
  a.updated_at,
  EXISTS (
    SELECT 1 FROM public.app_access o
    WHERE o.user_id = a.user_id
      AND o.app_name <> 'ledger'
      AND o.is_active = true
  ) AS also_other_app,
  COUNT(*) OVER (PARTITION BY a.updated_at) AS same_time_rows
FROM public.app_access a
LEFT JOIN auth.users u ON u.id = a.user_id
WHERE a.app_name = 'ledger'
  AND a.school_id = public.ledger_school_id()
ORDER BY same_time_rows DESC, a.updated_at, u.email;

-- -----------------------------------------------------------------------------
-- To remove one person's Ledger access (run by hand, one email at a time):
--
-- UPDATE public.app_access a
-- SET is_active = false, updated_at = now()
-- FROM auth.users u
-- WHERE u.id = a.user_id
--   AND u.email = 'teacher@example.com'
--   AND a.app_name = 'ledger'
--   AND a.school_id = public.ledger_school_id();
--
-- This only touches the Ledger row. Diary/LevelUp access is unchanged.
-- -----------------------------------------------------------------------------
