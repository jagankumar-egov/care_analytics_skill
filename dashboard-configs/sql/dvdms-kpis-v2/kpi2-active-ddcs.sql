-- KPI 2: Active DDCs
WITH
  -- PARAMETERS -- all optional, each with a default:
  --   dispense_date blank -> today in Asia/Kolkata
  --   store_id      blank -> every facility with a live institute mapping;
  --                 a MAIN store id -> that facility alone
  --   row_offset    blank -> 0  (page size is fixed at 1000, not a parameter)
  -- The [[ ]] brackets are what make a parameter optional. Nothing below may name a
  -- variable outside one of these blocks -- comments included -- or Metabase marks it
  -- required again and the default never applies.
  params AS (
    SELECT
      COALESCE(MAX(d), (NOW() AT TIME ZONE 'Asia/Kolkata')::DATE) AS dispense_date
    FROM
      (
        SELECT
          NULL::DATE AS d
        [[UNION ALL SELECT {{dispense_date}}::DATE]]
      ) supplied
  ),
  -- The reporting day as a half-open timestamp range, so the date comparisons below
  -- are ranges over a column instead of a function wrapped around one.
  win AS (
    SELECT
      p.dispense_date AS report_date,
      (p.dispense_date)::TIMESTAMP AT TIME ZONE 'Asia/Kolkata' AS t0,
      (p.dispense_date + 1)::TIMESTAMP AT TIME ZONE 'Asia/Kolkata' AS t1
    FROM
      params p
  ),
  -- Paging. The page size is fixed at 1000 here and is deliberately NOT a
  -- parameter, so a caller cannot widen it; only the offset is exposed. OFFSET
  -- without a stable sort repeats and skips rows between pages, so every ORDER BY
  -- below ends on a unique tiebreaker.
  page AS (
    SELECT
      1000::BIGINT AS lim,
      COALESCE(MAX(off), 0)::BIGINT AS off
    FROM
      (
        SELECT
          NULL::BIGINT AS off
        [[UNION ALL SELECT {{row_offset}}::BIGINT]]
      ) supplied
  ),
  -- Facility scope, resolved ONCE and before any scan -- this is the whole point of
  -- the rewrite. Two rules, in order:
  --   1. a store id names ONE facility, and only through its MAIN (is_default)
  --      store; a sub-store id matches no facility and the card comes back empty.
  --   2. no store id -> every facility that has a live DVDMS institute mapping.
  --      The join to the institute is INNER, so an unmapped facility is never in
  --      scope and no card can return its data by default.
  scope AS (
    SELECT
      f.id AS facility_id,
      f.name AS facility_name,
      i.id AS institute_id
    FROM
      facility_facility f
      JOIN care_dvdms_dvdmsinstitute i ON i.facility_id = f.id
      AND i.deleted = FALSE
    WHERE
      f.deleted = FALSE
      AND f.is_active = TRUE
      AND f.is_public = TRUE
      [[AND i.id IN (
        SELECT
          s.institute_id
        FROM
          care_dvdms_dvdmsstore s
        WHERE
          s.deleted = FALSE
          AND s.is_default = TRUE
          AND s.eaushadhi_store_id = {{store_id}}
      )]]
  ),
  -- Every location of every facility in scope. emr_facilitylocation.facility_id and
  -- emr_medicationdispense.location_id are both indexed, so this CTE is what lets the
  -- scans below use an index instead of reading the whole table.
  scope_loc AS (
    SELECT
      l.id,
      l.facility_id,
      sc.facility_name,
      l.name
    FROM
      emr_facilitylocation l
      JOIN scope sc ON sc.facility_id = l.facility_id
    WHERE
      l.deleted = FALSE
  ),
  -- The reporting day, in IST. day_end is the exclusive upper bound, so every window
  -- below ends at midnight IST after the selected date and the card is reproducible
  -- for any past date instead of drifting with NOW().
  bounds AS (
    SELECT
      w.t0 AS day_start,
      w.t1 AS day_end
    FROM
      win w
  ),
  dispenses AS (
    SELECT
      st.id AS store_pk,
      st.eaushadhi_store_id,
      st.eaushadhi_store_name,
      -- eAushadhi's store type (sststrTypeName) is only read from the lookup API to
      -- group the store picker; the store mapping never persists it, so STORE_TYPE
      -- stays NULL until that mapping writes the type into meta.
      st.meta ->> 'sststrTypeName' AS store_type,
      md.location_id,
      l.name AS location_name,
      l.facility_name,
      md.created_by_id,
      (COALESCE(md.when_handed_over, md.when_prepared, md.created_date) AT TIME ZONE 'Asia/Kolkata')::DATE AS dispense_date
    FROM
      emr_medicationdispense md
      JOIN scope_loc l ON l.id = md.location_id
      JOIN scope sc ON sc.facility_id = l.facility_id
      JOIN care_dvdms_dvdmsinstitute inst ON inst.id = sc.institute_id
      AND inst.deleted = FALSE
      -- STORE_ID and STORE_TYPE come from the store mapped to the DISPENSING
      -- LOCATION, not from the institute's default store. care_dvdms_dvdmsstore is
      -- UNIQUE on (institute, location) WHERE deleted = FALSE, so this matches at
      -- most one row -- no LATERAL + LIMIT 1 is needed to hold the fan-out at one.
      -- LEFT, not INNER, on purpose: a DDC that dispensed but has no store mapping
      -- must still appear. An INNER join would silently drop its dispensing activity,
      -- which is the very thing this card counts. Those rows carry a NULL STORE_ID.
      LEFT JOIN care_dvdms_dvdmsstore st
        ON st.location_id = md.location_id
        AND st.institute_id = inst.id
        AND st.deleted = FALSE
    WHERE
      md.deleted = FALSE
      AND md.status NOT IN ('cancelled', 'entered_in_error', 'stopped', 'declined')
      -- Half-open range on the dispense timestamp. Same rows as the old
      -- (... AT TIME ZONE ...)::DATE = day test, without wrapping the columns.
      AND COALESCE(md.when_handed_over, md.when_prepared, md.created_date) >= (SELECT t0 FROM win)
      AND COALESCE(md.when_handed_over, md.when_prepared, md.created_date) < (SELECT t1 FROM win)
  ),
  active_users AS (
    -- Same rule as KPI 1: any EMR write in the last 7 days
    SELECT created_by_id FROM emr_encounter, bounds b
    WHERE deleted = FALSE AND created_date >= b.day_end - INTERVAL '7 days' AND created_date < b.day_end
    UNION
    SELECT created_by_id FROM emr_medicationdispense, bounds b
    WHERE deleted = FALSE AND created_date >= b.day_end - INTERVAL '7 days' AND created_date < b.day_end
    UNION
    SELECT created_by_id FROM emr_deliveryorder, bounds b
    WHERE deleted = FALSE AND created_date >= b.day_end - INTERVAL '7 days' AND created_date < b.day_end
    UNION
    SELECT created_by_id FROM emr_requestorder, bounds b
    WHERE deleted = FALSE AND created_date >= b.day_end - INTERVAL '7 days' AND created_date < b.day_end
  )
SELECT
  d.eaushadhi_store_id AS "STORE_ID",
  d.eaushadhi_store_name AS "STORE_NAME",
  d.store_type AS "STORE_TYPE",
  d.location_name AS "DDC_NAME",
  d.facility_name AS "FACILITY_NAME",
  u.username AS "USER_ID",
  -- Falls back to the username for accounts with no first/last name
  COALESCE(NULLIF(TRIM(CONCAT_WS(' ', u.first_name, u.last_name)), ''), u.username) AS "USER_NAME",
  CASE
    WHEN au.created_by_id IS NULL THEN 'Inactive'
    ELSE 'Active'
  END AS "USER_ACTIVE_STATUS",
  u.last_login AS "LATEST_LOGIN_DATE",
  d.dispense_date AS "DISPENSE_DATE",
  COUNT(*) AS "NUMBER_OF_DISPENSES"
FROM
  dispenses d
  JOIN users_user u ON u.id = d.created_by_id
  LEFT JOIN active_users au ON au.created_by_id = u.id
GROUP BY
  d.store_pk,
  d.eaushadhi_store_id,
  d.eaushadhi_store_name,
  d.store_type,
  d.location_id,
  d.location_name,
  d.facility_name,
  u.id,
  au.created_by_id,
  d.dispense_date
ORDER BY
  "FACILITY_NAME",
  "STORE_NAME",
  "DDC_NAME",
  "DISPENSE_DATE" DESC,
  "USER_NAME",
  -- location_id, not just DDC_NAME: a CARE location name is only unique within a
  -- facility, so the name alone does not totally order the rows and OFFSET paging
  -- could repeat or skip one.
  d.location_id,
  u.id
LIMIT
  (SELECT lim FROM page)
OFFSET
  (SELECT off FROM page);
